#!/usr/bin/env python3
"""BRDP Server — screen capture, H.264/HEVC encode, UDP stream, input injection."""

import argparse
import json
import logging
import socket
import struct
import sys
import threading
import time
from fractions import Fraction

import numpy as np

log = logging.getLogger("brdp")

# ── Protocol Constants ──────────────────────────────────────────────────────

BRDP_MAGIC = b"\xBD\x01"
BRDP_VERSION = 1
HEADER_SIZE = 16
MAX_PAYLOAD = 1300

MSG_HANDSHAKE_REQ = 0x01
MSG_HANDSHAKE_RSP = 0x02
MSG_INPUT = 0x03
MSG_QUALITY = 0x04
MSG_PING = 0x05
MSG_PONG = 0x06
MSG_DISCONNECT = 0x07
MSG_KEYFRAME_REQ = 0x08

INPUT_MOUSE_MOVE = 0x01
INPUT_MOUSE_BUTTON = 0x02
INPUT_MOUSE_SCROLL = 0x03
INPUT_KEY_DOWN = 0x04
INPUT_KEY_UP = 0x05

FLAG_KEYFRAME = 0x01
FLAG_END_OF_FRAME = 0x02

# macOS CGKeyCode → Windows VK code
MAC_TO_VK = {
    0: 0x41, 1: 0x53, 2: 0x44, 3: 0x46, 4: 0x48, 5: 0x47, 6: 0x5A, 7: 0x58,
    8: 0x43, 9: 0x56, 11: 0x42, 12: 0x51, 13: 0x57, 14: 0x45, 15: 0x52,
    16: 0x59, 17: 0x54, 18: 0x31, 19: 0x32, 20: 0x33, 21: 0x34, 22: 0x36,
    23: 0x35, 24: 0x3D, 25: 0x39, 26: 0x37, 27: 0xBD, 28: 0x38, 29: 0x30,
    30: 0xDD, 31: 0x4F, 32: 0x55, 33: 0xDB, 34: 0x49, 35: 0x50,
    36: 0x0D, 37: 0x4C, 38: 0x4A, 39: 0xDE, 40: 0x4B, 41: 0xBA,
    42: 0xDC, 43: 0xBC, 44: 0xBF, 45: 0x4E, 46: 0x4D, 47: 0xBE,
    48: 0x09, 49: 0x20, 50: 0xC0, 51: 0x08, 53: 0x1B,
    54: 0x5B, 55: 0x5B,
    56: 0x10, 57: 0x14, 58: 0x12, 59: 0x11,
    123: 0x25, 124: 0x27, 125: 0x28, 126: 0x26,
    122: 0x70, 120: 0x71, 99: 0x72, 118: 0x73, 96: 0x74,
    97: 0x75, 98: 0x76, 100: 0x77, 101: 0x78, 109: 0x79,
    103: 0x7B, 111: 0x7C,
    117: 0x2E, 116: 0x21, 121: 0x22, 115: 0x24, 119: 0x23,
}


# ── Screen Capture ──────────────────────────────────────────────────────────

class ScreenCapture:
    """Screen capture. Tries dxcam (DXGI) on Windows, falls back to mss."""

    def __init__(self, target_fps=60, monitor=0):
        self.target_fps = target_fps
        self.width = 0
        self.height = 0
        self._backend = None
        self._init(monitor)

    def _init(self, idx):
        try:
            import dxcam
            self._cam = dxcam.create(output_idx=idx, output_color="BGRA")
            self.width, self.height = self._cam.width, self._cam.height
            self._backend = "dxcam"
            self.channels = 4
            log.info("Capture: dxcam (DXGI) %dx%d BGRA", self.width, self.height)
            return
        except Exception:
            pass

        import mss
        self._sct = mss.MSS()
        mon = self._sct.monitors[idx + 1]
        self.width, self.height = mon["width"], mon["height"]
        self._monitor = mon
        self._backend = "mss"
        self.channels = 4
        log.info("Capture: mss %dx%d BGRA", self.width, self.height)

    def grab(self):
        if self._backend == "dxcam":
            return self._cam.grab()
        img = self._sct.grab(self._monitor)
        return np.array(img)[:, :, :4].copy()

    def start(self):
        if self._backend == "dxcam":
            self._cam.start(target_fps=self.target_fps, video_mode=True)

    def stop(self):
        if self._backend == "dxcam" and hasattr(self._cam, "stop"):
            self._cam.stop()


# ── Video Encoder ───────────────────────────────────────────────────────────

class VideoEncoder:
    """Video encoder via PyAV. HEVC preferred for high-res, H.264 fallback."""

    # (codec_name, presets, max_width_limit)
    CODECS = [
        ("hevc_nvenc", {"preset": "p1", "tune": "ull", "rc": "cbr",
                        "delay": "0", "rc-lookahead": "0"}, 8192),
        ("h264_nvenc", {"preset": "p1", "tune": "ull", "rc": "cbr",
                        "delay": "0", "rc-lookahead": "0"}, 4096),
        ("hevc_amf",   {"usage": "ultralowlatency", "quality": "speed", "rc": "cbr"}, 8192),
        ("h264_amf",   {"usage": "ultralowlatency", "quality": "speed", "rc": "cbr"}, 4096),
        ("libx265",    {"preset": "ultrafast", "tune": "zerolatency"}, 99999),
        ("libx264",    {"preset": "ultrafast", "tune": "zerolatency"}, 99999),
    ]

    def __init__(self, width, height, fps=60, bitrate=30_000_000, max_width=0):
        import av as _av
        self.av = _av
        self.src_w, self.src_h = width, height
        self.enc_w, self.enc_h = width, height
        self.codec_name = None
        self._use_bgr = False
        self.pts = 0
        self._open_encoder(fps, bitrate, max_width)

    def _calc_size(self, max_w):
        if self.src_w > max_w:
            scale = max_w / self.src_w
            return max_w, int(self.src_h * scale) & ~1
        return self.src_w, self.src_h

    def _make_ctx(self, name, fps, bitrate):
        ctx = self.av.CodecContext.create(name, "w")
        ctx.width = self.enc_w
        ctx.height = self.enc_h
        use_bgr = "nvenc" in name or "amf" in name
        ctx.pix_fmt = "bgr0" if use_bgr else "yuv420p"
        ctx.framerate = Fraction(fps, 1)
        ctx.time_base = Fraction(1, fps)
        ctx.bit_rate = bitrate
        ctx.gop_size = max(fps // 2, 15)
        self._use_bgr = use_bgr
        return ctx

    def _open_encoder(self, fps, bitrate, user_max_w):
        for name, presets, codec_max_w in self.CODECS:
            try:
                self.av.Codec(name, "w")
            except Exception:
                log.debug("Encoder %s unavailable", name)
                continue

            eff_max = codec_max_w
            if user_max_w > 0:
                eff_max = min(user_max_w, codec_max_w)
            self.enc_w, self.enc_h = self._calc_size(eff_max)

            for use_presets in [True, False]:
                try:
                    ctx = self._make_ctx(name, fps, bitrate)
                    if use_presets:
                        for k, v in presets.items():
                            try:
                                ctx.options[k] = v
                            except Exception:
                                pass
                    ctx.open()
                    self.ctx = ctx
                    self.codec_name = name
                    log.info("Encoder: %s %dx%d@%d bitrate=%d",
                             name, self.enc_w, self.enc_h, fps, bitrate)
                    if (self.src_w, self.src_h) != (self.enc_w, self.enc_h):
                        log.info("Downscale: %dx%d → %dx%d",
                                 self.src_w, self.src_h, self.enc_w, self.enc_h)
                    return
                except Exception as e:
                    tag = "presets" if use_presets else "bare"
                    log.warning("Encoder %s failed (%s): %s", name, tag, e)

        raise RuntimeError("No encoder works for %dx%d" % (self.src_w, self.src_h))

    @property
    def is_hevc(self):
        return self.codec_name is not None and (
            "hevc" in self.codec_name or "265" in self.codec_name)

    def encode(self, frame, force_key=False):
        if self._use_bgr:
            vf = self.av.VideoFrame.from_ndarray(frame, format="bgra")
            if (frame.shape[1], frame.shape[0]) != (self.enc_w, self.enc_h):
                vf = vf.reformat(width=self.enc_w, height=self.enc_h, format="bgr0")
        else:
            vf = self.av.VideoFrame.from_ndarray(frame[:, :, :3], format="bgr24")
            vf = vf.reformat(width=self.enc_w, height=self.enc_h, format="yuv420p")
        vf.pts = self.pts
        self.pts += 1
        if force_key:
            vf.pict_type = self.av.video.frame.PictureType.I
        packets = self.ctx.encode(vf)
        if not packets:
            return None
        data = b"".join(bytes(p) for p in packets)
        is_key = any(p.is_keyframe for p in packets)
        return data, is_key

    def close(self):
        self.ctx.close()


# ── Input Handler ───────────────────────────────────────────────────────────

class InputHandler:
    """Inject keyboard/mouse on Windows via SendInput."""

    def __init__(self, screen_w, screen_h):
        self.sw, self.sh = screen_w, screen_h
        self._win = sys.platform == "win32"
        if self._win:
            import ctypes
            self.u32 = ctypes.windll.user32

    def handle(self, etype, data):
        if not self._win:
            return
        if etype == INPUT_MOUSE_MOVE:
            x, y = struct.unpack(">HH", data[:4])
            self.u32.SetCursorPos(int(x / 65535 * self.sw), int(y / 65535 * self.sh))
        elif etype == INPUT_MOUSE_BUTTON:
            btn, state = data[0], data[1]
            flags = {(0, 1): 0x0002, (0, 0): 0x0004,
                     (1, 1): 0x0008, (1, 0): 0x0010}.get((btn, state), 0)
            if flags:
                self.u32.mouse_event(flags, 0, 0, 0, 0)
        elif etype == INPUT_MOUSE_SCROLL:
            _, dy = struct.unpack(">hh", data[:4])
            if dy:
                self.u32.mouse_event(0x0800, 0, 0, dy * 120, 0)
        elif etype in (INPUT_KEY_DOWN, INPUT_KEY_UP):
            mac_key = struct.unpack(">H", data[:2])[0]
            vk = MAC_TO_VK.get(mac_key)
            if vk:
                flags = 0 if etype == INPUT_KEY_DOWN else 0x0002
                self.u32.keybd_event(vk, 0, flags, 0)


# ── Transport ───────────────────────────────────────────────────────────────

def make_packet(frame_id, frag_idx, frag_count, flags, ts_ms, payload):
    hdr = struct.pack(">2sBBIHHI",
                      BRDP_MAGIC, flags, 0,
                      frame_id, frag_idx, frag_count, ts_ms)
    return hdr + payload


def send_frame(sock, addr, frame_id, ts_ms, h264, is_key):
    frags = [h264[i:i + MAX_PAYLOAD] for i in range(0, len(h264), MAX_PAYLOAD)]
    total = len(frags)
    pace = total > 30
    for idx, frag in enumerate(frags):
        flags = 0
        if is_key:
            flags |= FLAG_KEYFRAME
        if idx == total - 1:
            flags |= FLAG_END_OF_FRAME
        sock.sendto(make_packet(frame_id, idx, total, flags, ts_ms, frag), addr)
        if pace and idx & 15 == 15:
            time.sleep(0.0001)


def recv_exact(sock, n):
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            return None
        buf.extend(chunk)
    return bytes(buf)


# ── Server ──────────────────────────────────────────────────────────────────

class BRDPServer:
    def __init__(self, bind="0.0.0.0", port=9870, vport=9871,
                 fps=60, bitrate=30_000_000, monitor=0, max_width=0):
        self.bind = bind
        self.port = port
        self.vport = vport
        self.fps = fps
        self.bitrate = bitrate
        self.monitor = monitor
        self.max_width = max_width
        self.running = False
        self._force_key = False

    def start(self):
        cap = ScreenCapture(self.fps, self.monitor)
        inp = InputHandler(cap.width, cap.height)

        # TCP listener
        tsock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        tsock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        tsock.bind((self.bind, self.port))
        tsock.listen(1)

        # UDP socket
        usock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        usock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4 * 1024 * 1024)
        usock.bind((self.bind, self.vport))

        log.info("Listening  TCP %s:%d  UDP :%d", self.bind, self.port, self.vport)
        log.info("Waiting for client...")

        conn, addr = tsock.accept()
        conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        log.info("Client TCP: %s", addr)

        try:
            client_info = self._recv_handshake(conn)
        except Exception as e:
            log.error("Handshake failed: %s", e)
            conn.close()
            return

        enc = VideoEncoder(cap.width, cap.height, self.fps, self.bitrate, self.max_width)
        self._send_handshake(conn, enc)

        # Wait for UDP registration
        log.info("Waiting for UDP registration...")
        data, client_addr = usock.recvfrom(64)
        if data[:2] != BRDP_MAGIC:
            log.error("Bad UDP registration")
            return
        log.info("Client UDP: %s", client_addr)

        self.running = True

        # Input thread
        threading.Thread(target=self._input_loop, args=(conn, inp), daemon=True).start()

        # Stream
        codec = "hevc" if enc.is_hevc else "h264"
        log.info("Streaming %s %dx%d@%d → %s", codec, enc.enc_w, enc.enc_h, self.fps, client_addr)
        self._stream(cap, enc, usock, client_addr)

        enc.close()
        cap.stop()
        conn.close()
        usock.close()
        tsock.close()

    def _recv_handshake(self, conn):
        length = struct.unpack(">I", recv_exact(conn, 4))[0]
        msg = recv_exact(conn, length)
        if msg[0] != MSG_HANDSHAKE_REQ:
            raise ValueError("expected handshake req")
        req = json.loads(msg[1:])
        log.info("Client hello: %s", req)
        return req

    def _send_handshake(self, conn, enc):
        codec = "hevc" if enc.is_hevc else "h264"
        rsp = json.dumps({
            "version": BRDP_VERSION,
            "width": enc.enc_w,
            "height": enc.enc_h,
            "fps": self.fps,
            "udp_port": self.vport,
            "codec": codec,
        }).encode()
        conn.sendall(struct.pack(">IB", len(rsp) + 1, MSG_HANDSHAKE_RSP) + rsp)

    def _capture_thread(self, cap, frame_slot, lock):
        while self.running:
            frame = cap.grab()
            if frame is not None:
                with lock:
                    frame_slot[0] = frame

    def _stream(self, cap, enc, usock, addr):
        if sys.platform == "win32":
            try:
                import ctypes
                ctypes.windll.winmm.timeBeginPeriod(1)
            except Exception:
                pass

        cap.start()

        frame_slot = [None]
        lock = threading.Lock()
        threading.Thread(
            target=self._capture_thread, args=(cap, frame_slot, lock),
            daemon=True
        ).start()

        # Wait for first frame
        while self.running and frame_slot[0] is None:
            time.sleep(0.005)

        fid = 0
        sent = 0
        skipped = 0
        idle = 0
        last_stat = time.monotonic()
        prev_frame = None
        prev_check = 0
        while self.running:
            with lock:
                frame = frame_slot[0]
            if frame is None or frame is prev_frame:
                time.sleep(0.001)
                continue
            prev_frame = frame
            force_key = self._force_key
            if force_key:
                self._force_key = False

            h = frame.shape[0]
            check = int(frame[0].sum()) + int(frame[h//3].sum()) + int(frame[2*h//3].sum())
            if check == prev_check and not force_key:
                idle += 1
                if idle < self.fps * 3:
                    continue
            prev_check = check
            idle = 0

            result = enc.encode(frame, force_key=force_key)
            if result is None:
                skipped += 1
                continue
            coded, is_key = result
            ts = int(time.monotonic() * 1000) & 0xFFFFFFFF
            send_frame(usock, addr, fid, ts, coded, is_key)
            fid = (fid + 1) & 0xFFFFFFFF
            sent += 1
            now = time.monotonic()
            if now - last_stat >= 2.0:
                log.info("[server] sent:%d/2s  skipped:%d  bytes/frame:~%d",
                         sent, skipped, len(coded))
                sent = 0
                skipped = 0
                last_stat = now

    def _input_loop(self, conn, inp):
        try:
            while self.running:
                raw = recv_exact(conn, 4)
                if not raw:
                    break
                length = struct.unpack(">I", raw)[0]
                msg = recv_exact(conn, length)
                if not msg:
                    break
                mtype = msg[0]
                if mtype == MSG_INPUT:
                    inp.handle(msg[1], msg[2:])
                elif mtype == MSG_KEYFRAME_REQ:
                    self._force_key = True
                    log.info("Client requested keyframe")
                elif mtype == MSG_PING:
                    conn.sendall(struct.pack(">IB", 1, MSG_PONG))
                elif mtype == MSG_DISCONNECT:
                    self.running = False
                    break
        except (ConnectionError, OSError):
            self.running = False


def main():
    p = argparse.ArgumentParser(description="BRDP Server")
    p.add_argument("--bind", default="0.0.0.0")
    p.add_argument("--port", type=int, default=9870, help="TCP control port")
    p.add_argument("--video-port", type=int, default=9871, help="UDP video port")
    p.add_argument("--fps", type=int, default=60)
    p.add_argument("--bitrate", type=int, default=30_000_000)
    p.add_argument("--monitor", type=int, default=0)
    p.add_argument("--max-width", type=int, default=0,
                   help="Downscale cap (0=native, codec limit applies)")
    p.add_argument("-v", "--verbose", action="store_true")
    a = p.parse_args()

    logging.basicConfig(
        level=logging.DEBUG if a.verbose else logging.INFO,
        format="%(asctime)s [%(levelname)s] %(message)s",
    )

    srv = BRDPServer(a.bind, a.port, a.video_port, a.fps, a.bitrate, a.monitor, a.max_width)
    try:
        srv.start()
    except KeyboardInterrupt:
        log.info("Shutting down")
        srv.running = False


if __name__ == "__main__":
    main()
