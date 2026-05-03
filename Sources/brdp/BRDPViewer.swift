import Foundation
import AppKit
import CoreMedia
import VideoToolbox
import MetalKit

// MARK: - Frame Assembler

class FrameAssembler {
    private var pending: [UInt32: PendingFrame] = [:]
    var onFrameLoss: (() -> Void)?

    class PendingFrame {
        var fragments: [Int: Data] = [:]
        var totalFragments: Int = 0
        var isKeyframe: Bool = false
    }

    func addPacket(_ pkt: BRDPVideoPacket) -> (Data, Bool)? {
        let frame: PendingFrame
        if let existing = pending[pkt.frameId] {
            frame = existing
        } else {
            frame = PendingFrame()
            pending[pkt.frameId] = frame
        }
        frame.fragments[Int(pkt.fragmentIndex)] = pkt.payload
        frame.totalFragments = Int(pkt.fragmentCount)
        if pkt.isKeyframe { frame.isKeyframe = true }

        guard frame.fragments.count == frame.totalFragments else { return nil }

        var data = Data(capacity: frame.totalFragments * BRDPConstants.maxPayload)
        for i in 0..<frame.totalFragments {
            guard let frag = frame.fragments[i] else { return nil }
            data.append(frag)
        }
        let isKey = frame.isKeyframe
        pending.removeValue(forKey: pkt.frameId)
        let cutoff = pkt.frameId > 30 ? pkt.frameId - 30 : 0
        var dropped = 0
        for key in pending.keys where key < cutoff {
            pending.removeValue(forKey: key)
            dropped += 1
        }
        if dropped > 0 { onFrameLoss?() }
        return (data, isKey)
    }
}

// MARK: - Metal Video Display

private let metalShaderSource = """
#include <metal_stdlib>
using namespace metal;
struct V { float4 pos [[position]]; float2 uv; };
vertex V vs(uint vid [[vertex_id]]) {
    float2 p[4] = {float2(-1,-1), float2(1,-1), float2(-1,1), float2(1,1)};
    float2 u[4] = {float2(0,1), float2(1,1), float2(0,0), float2(1,0)};
    return {float4(p[vid],0,1), u[vid]};
}
fragment float4 fs(V in [[stage_in]], texture2d<float> t [[texture(0)]]) {
    constexpr sampler s(mag_filter::linear, min_filter::linear);
    return t.sample(s, in.uv);
}
"""

class MetalVideoDisplay: NSObject, MTKViewDelegate {
    let mtkView: MTKView
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private var textureCache: CVMetalTextureCache?
    private var currentPB: CVPixelBuffer?
    private let pbLock = NSLock()

    init?(frame: CGRect) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let cq = device.makeCommandQueue() else { return nil }
        self.device = device
        self.commandQueue = cq
        self.mtkView = MTKView(frame: frame, device: device)

        let lib = try! device.makeLibrary(source: metalShaderSource, options: nil)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = lib.makeFunction(name: "vs")
        desc.fragmentFunction = lib.makeFunction(name: "fs")
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        self.pipelineState = try! device.makeRenderPipelineState(descriptor: desc)
        super.init()

        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
        mtkView.delegate = self
        mtkView.isPaused = false
        mtkView.enableSetNeedsDisplay = false
        mtkView.preferredFramesPerSecond = 120
        mtkView.colorPixelFormat = .bgra8Unorm
    }

    private var hasNewFrame = false

    func updatePixelBuffer(_ pb: CVPixelBuffer) {
        pbLock.lock()
        currentPB = pb
        hasNewFrame = true
        pbLock.unlock()
    }

    func draw(in view: MTKView) {
        pbLock.lock()
        let pb = currentPB
        let isNew = hasNewFrame
        hasNewFrame = false
        pbLock.unlock()
        guard isNew, let pb = pb, let cache = textureCache,
              let drawable = view.currentDrawable,
              let rpd = view.currentRenderPassDescriptor else { return }

        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        var cvTex: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, w, h, 0, &cvTex)
        guard let cvTex = cvTex, let texture = CVMetalTextureGetTexture(cvTex) else { return }

        let cb = commandQueue.makeCommandBuffer()!
        let enc = cb.makeRenderCommandEncoder(descriptor: rpd)!
        enc.setRenderPipelineState(pipelineState)
        enc.setFragmentTexture(texture, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
        cb.present(drawable)
        cb.commit()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
}

// MARK: - Video Decoder (H.264 + HEVC)

private let vtDecoderCallback: VTDecompressionOutputCallback = { refcon, _, status, _, imageBuffer, _, _ in
    guard status == noErr, let pb = imageBuffer, let refcon = refcon else { return }
    let decoder = Unmanaged<VTVideoDecoder>.fromOpaque(refcon).takeUnretainedValue()
    decoder.onPixelBuffer?(pb)
}

class VTVideoDecoder {
    let isHEVC: Bool
    private var vps: Data?
    private var sps: Data?
    private var pps: Data?
    private var formatDesc: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    var onPixelBuffer: ((CVPixelBuffer) -> Void)?

    init(hevc: Bool) {
        self.isHEVC = hevc
    }

    func processFrame(_ data: Data) {
        let nalUnits = Self.parseNALUnits(from: data)
        var slices: [Data] = []

        for nal in nalUnits {
            guard !nal.isEmpty else { continue }
            if isHEVC {
                let nalType = (nal[0] >> 1) & 0x3F
                switch nalType {
                case 32: if vps != nal { vps = nal; formatDesc = nil; resetSession() }
                case 33: if sps != nal { sps = nal; formatDesc = nil; resetSession() }
                case 34: if pps != nal { pps = nal; formatDesc = nil; resetSession() }
                case 0...21: slices.append(nal)
                default: break
                }
            } else {
                let nalType = nal[0] & 0x1F
                switch nalType {
                case 7: if sps != nal { sps = nal; formatDesc = nil; resetSession() }
                case 8: if pps != nal { pps = nal; formatDesc = nil; resetSession() }
                case 1, 5: slices.append(nal)
                default: break
                }
            }
        }

        if formatDesc == nil {
            if isHEVC, let v = vps, let s = sps, let p = pps {
                formatDesc = createHEVCFormat(vps: v, sps: s, pps: p)
            } else if !isHEVC, let s = sps, let p = pps {
                formatDesc = createH264Format(sps: s, pps: p)
            }
        }
        guard let fmt = formatDesc else { return }
        if session == nil { createSession(format: fmt) }
        guard let sess = session else { return }

        for slice in slices {
            decodeNAL(slice, format: fmt, session: sess)
        }
    }

    private func createH264Format(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var desc: CMVideoFormatDescription?
        let spsArr = Array(sps)
        let ppsArr = Array(pps)
        let _ = spsArr.withUnsafeBufferPointer { spsBuf in
            ppsArr.withUnsafeBufferPointer { ppsBuf in
                let ptrs = [spsBuf.baseAddress!, ppsBuf.baseAddress!]
                let sizes = [sps.count, pps.count]
                return ptrs.withUnsafeBufferPointer { ptrsBuf in
                    sizes.withUnsafeBufferPointer { sizesBuf in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault, parameterSetCount: 2,
                            parameterSetPointers: ptrsBuf.baseAddress!,
                            parameterSetSizes: sizesBuf.baseAddress!,
                            nalUnitHeaderLength: 4, formatDescriptionOut: &desc
                        )
                    }
                }
            }
        }
        return desc
    }

    private func createHEVCFormat(vps: Data, sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var desc: CMVideoFormatDescription?
        let vpsArr = Array(vps)
        let spsArr = Array(sps)
        let ppsArr = Array(pps)
        let _ = vpsArr.withUnsafeBufferPointer { vpsBuf in
            spsArr.withUnsafeBufferPointer { spsBuf in
                ppsArr.withUnsafeBufferPointer { ppsBuf in
                    let ptrs = [vpsBuf.baseAddress!, spsBuf.baseAddress!, ppsBuf.baseAddress!]
                    let sizes = [vps.count, sps.count, pps.count]
                    return ptrs.withUnsafeBufferPointer { ptrsBuf in
                        sizes.withUnsafeBufferPointer { sizesBuf in
                            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                                allocator: kCFAllocatorDefault, parameterSetCount: 3,
                                parameterSetPointers: ptrsBuf.baseAddress!,
                                parameterSetSizes: sizesBuf.baseAddress!,
                                nalUnitHeaderLength: 4, extensions: nil,
                                formatDescriptionOut: &desc
                            )
                        }
                    }
                }
            }
        }
        return desc
    }

    private func createSession(format: CMVideoFormatDescription) {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var record = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: vtDecoderCallback,
            decompressionOutputRefCon: refcon
        )
        var s: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: format,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: &record, decompressionSessionOut: &s
        )
        if status == noErr, let s = s {
            VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            session = s
        }
    }

    private func decodeNAL(_ nal: Data, format: CMVideoFormatDescription, session: VTDecompressionSession) {
        let avccLen = 4 + nal.count
        var avcc = Data(count: avccLen)
        var len = UInt32(nal.count).bigEndian
        avcc.replaceSubrange(0..<4, with: Data(bytes: &len, count: 4))
        avcc.replaceSubrange(4..<avccLen, with: nal)

        var bb: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: avccLen,
            blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: avccLen,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &bb
        )
        guard status == noErr, let blockBuf = bb else { return }
        let _ = avcc.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(
                with: $0.baseAddress!, blockBuffer: blockBuf,
                offsetIntoDestination: 0, dataLength: avccLen
            )
        }

        var sampleBuf: CMSampleBuffer?
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sz = avccLen
        status = CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: blockBuf, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sz, sampleBufferOut: &sampleBuf
        )
        guard status == noErr, let sb = sampleBuf else { return }

        let decodeFlags = VTDecodeFrameFlags._EnableAsynchronousDecompression
        var infoFlags = VTDecodeInfoFlags()
        VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sb, flags: decodeFlags,
            frameRefcon: nil, infoFlagsOut: &infoFlags
        )
    }

    private func resetSession() {
        if let s = session {
            VTDecompressionSessionInvalidate(s)
            session = nil
        }
    }

    deinit { resetSession() }

    static func parseNALUnits(from data: Data) -> [Data] {
        let bytes = Array(data)
        guard bytes.count > 4 else { return [] }
        var positions: [(codeStart: Int, dataStart: Int)] = []

        var i = 0
        while i < bytes.count - 2 {
            if bytes[i] == 0 && bytes[i + 1] == 0 {
                if i + 3 < bytes.count && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                    positions.append((i, i + 4))
                    i += 4; continue
                } else if bytes[i + 2] == 1 {
                    positions.append((i, i + 3))
                    i += 3; continue
                }
            }
            i += 1
        }

        var units: [Data] = []
        for j in 0..<positions.count {
            let start = positions[j].dataStart
            let end = (j + 1 < positions.count) ? positions[j + 1].codeStart : bytes.count
            if start < end { units.append(Data(bytes[start..<end])) }
        }
        return units
    }
}

// MARK: - Video View

class BRDPVideoView: NSView {
    private let cursorLayer = CALayer()
    var metalDisplay: MetalVideoDisplay?
    var onInput: ((UInt8, Data) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
    }

    func attachMetal(_ display: MetalVideoDisplay) {
        metalDisplay = display
        let mtk = display.mtkView
        mtk.frame = bounds
        mtk.autoresizingMask = [.width, .height]
        addSubview(mtk)
        setupCursorOverlay()
    }

    private func setupCursorOverlay() {
        let img = NSCursor.arrow.image
        cursorLayer.contents = img.cgImage(forProposedRect: nil, context: nil, hints: nil)
        cursorLayer.bounds = CGRect(origin: .zero, size: img.size)
        cursorLayer.anchorPoint = CGPoint(x: 0, y: 1)
        cursorLayer.zPosition = 100
        cursorLayer.isHidden = true
        layer?.addSublayer(cursorLayer)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateContentsScale()
    }

    private func updateContentsScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        cursorLayer.contentsScale = scale
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    private var lastMouseTime: TimeInterval = 0

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        NSCursor.hide()
        cursorLayer.isHidden = false
    }

    override func mouseExited(with event: NSEvent) {
        NSCursor.unhide()
        cursorLayer.isHidden = true
    }

    override func mouseMoved(with e: NSEvent) { updateCursor(e); sendMouse(e) }
    override func mouseDragged(with e: NSEvent) { updateCursor(e); sendMouse(e) }
    override func rightMouseDragged(with e: NSEvent) { updateCursor(e); sendMouse(e) }

    override func mouseDown(with e: NSEvent) { updateCursor(e); sendButton(0, 1) }
    override func mouseUp(with e: NSEvent) { sendButton(0, 0) }
    override func rightMouseDown(with e: NSEvent) { updateCursor(e); sendButton(1, 1) }
    override func rightMouseUp(with e: NSEvent) { sendButton(1, 0) }

    override func scrollWheel(with e: NSEvent) {
        let dx = Int16(clamping: Int(e.scrollingDeltaX))
        let dy = Int16(clamping: Int(e.scrollingDeltaY))
        var d = Data()
        withUnsafeBytes(of: dx.bigEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: dy.bigEndian) { d.append(contentsOf: $0) }
        onInput?(BRDPInputType.mouseScroll.rawValue, d)
    }

    override func keyDown(with e: NSEvent) { sendKey(e, .keyDown) }
    override func keyUp(with e: NSEvent) { sendKey(e, .keyUp) }

    private func updateCursor(_ e: NSEvent) {
        let pt = convert(e.locationInWindow, from: nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.position = pt
        CATransaction.commit()
    }

    private func sendMouse(_ e: NSEvent) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastMouseTime >= 0.008 else { return }
        lastMouseTime = now
        let pt = convert(e.locationInWindow, from: nil)
        let x = UInt16(clamping: Int(pt.x / bounds.width * 65535))
        let y = UInt16(clamping: Int((1 - pt.y / bounds.height) * 65535))
        var d = Data()
        withUnsafeBytes(of: x.bigEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: y.bigEndian) { d.append(contentsOf: $0) }
        onInput?(BRDPInputType.mouseMove.rawValue, d)
    }

    private func sendButton(_ btn: UInt8, _ state: UInt8) {
        onInput?(BRDPInputType.mouseButton.rawValue, Data([btn, state]))
    }

    private func sendKey(_ e: NSEvent, _ type: BRDPInputType) {
        let code = UInt16(e.keyCode).bigEndian
        var d = Data()
        withUnsafeBytes(of: code) { d.append(contentsOf: $0) }
        onInput?(type.rawValue, d)
    }
}

// MARK: - Session

class BRDPSession: NSObject, NSWindowDelegate {
    let host: String
    let tcpPort: UInt16
    let udpPort: UInt16
    private var tcpSock: Int32 = -1
    private var udpSock: Int32 = -1
    private var running = true
    private let sendQueue = DispatchQueue(label: "brdp.tcp-send", qos: .userInteractive)

    init(host: String, tcpPort: UInt16 = 9870, udpPort: UInt16 = 9871) {
        self.host = host
        self.tcpPort = tcpPort
        self.udpPort = udpPort
    }

    func start() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)

        let info = try connectAndHandshake()
        print("  Server: \(info.codec) \(info.width)x\(info.height)@\(info.fps)")

        setupUDP(serverUDPPort: info.udpPort)
        sendUDPRegistration(serverUDPPort: info.udpPort)

        let screen = NSScreen.main!
        let screenFrame = screen.frame
        let videoView = BRDPVideoView(frame: NSRect(origin: .zero, size: screenFrame.size))
        videoView.onInput = { [weak self] type, data in
            self?.sendInput(type: type, data: data)
        }

        let window = NSWindow(
            contentRect: screenFrame,
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.contentView = videoView
        window.title = "BRDP — \(host)"
        window.delegate = self
        window.collectionBehavior = [.fullScreenPrimary]
        window.center()
        window.makeKeyAndOrderFront(nil)

        guard let metalDisplay = MetalVideoDisplay(frame: NSRect(origin: .zero, size: screenFrame.size)) else {
            throw BRDPError.connectionFailed
        }
        videoView.attachMetal(metalDisplay)

        let decoder = VTVideoDecoder(hevc: info.codec == "hevc")
        decoder.onPixelBuffer = { [weak metalDisplay] pb in
            metalDisplay?.updatePixelBuffer(pb)
        }

        let assembler = FrameAssembler()
        assembler.onFrameLoss = { [weak self] in
            self?.sendKeyframeRequest()
        }

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            self?.receiveLoop(assembler: assembler, decoder: decoder)
        }

        app.activate(ignoringOtherApps: true)
        DispatchQueue.main.async {
            window.toggleFullScreen(nil)
        }
        app.run()

        // Restore terminal after NSApplication exits
        var term = termios()
        tcgetattr(STDIN_FILENO, &term)
        term.c_lflag |= tcflag_t(ECHO | ICANON)
        tcsetattr(STDIN_FILENO, TCSANOW, &term)
    }

    func windowWillClose(_ notification: Notification) {
        running = false
        sendDisconnect()
        if tcpSock >= 0 { close(tcpSock) }
        if udpSock >= 0 { close(udpSock) }
        let app = NSApplication.shared
        app.stop(nil)
        let event = NSEvent.otherEvent(
            with: .applicationDefined, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, subtype: 0, data1: 0, data2: 0
        )!
        app.postEvent(event, atStart: true)
    }

    // MARK: TCP

    private func connectAndHandshake() throws -> BRDPServerInfo {
        tcpSock = socket(AF_INET, SOCK_STREAM, 0)
        guard tcpSock >= 0 else { throw BRDPError.connectionFailed }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = tcpPort.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else {
            throw BRDPError.invalidHost
        }

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(tcpSock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { throw BRDPError.connectionFailed }

        var flag: Int32 = 1
        setsockopt(tcpSock, IPPROTO_TCP, TCP_NODELAY, &flag, socklen_t(MemoryLayout<Int32>.size))

        let screen = NSScreen.main ?? NSScreen.screens.first
        let scale = screen?.backingScaleFactor ?? 2.0
        let screenW = Int((screen?.frame.width ?? 1920) * scale)
        let screenH = Int((screen?.frame.height ?? 1080) * scale)
        let req = try JSONSerialization.data(withJSONObject: [
            "version": BRDPConstants.version,
            "screen_width": screenW,
            "screen_height": screenH
        ] as [String: Any])
        sendTCPMessage(type: .handshakeReq, data: req)

        guard let rspData = recvTCPMessage() else { throw BRDPError.handshakeFailed }
        guard rspData[0] == BRDPMessageType.handshakeRsp.rawValue else { throw BRDPError.handshakeFailed }

        let rsp = try JSONSerialization.jsonObject(with: rspData[1...]) as! [String: Any]
        return BRDPServerInfo(
            width: rsp["width"] as! Int,
            height: rsp["height"] as! Int,
            fps: rsp["fps"] as! Int,
            udpPort: UInt16(rsp["udp_port"] as! Int),
            codec: rsp["codec"] as? String ?? "h264"
        )
    }

    private func sendTCPMessage(type: BRDPMessageType, data: Data) {
        var length = UInt32(data.count + 1).bigEndian
        var msgType = type.rawValue
        Darwin.send(tcpSock, &length, 4, 0)
        Darwin.send(tcpSock, &msgType, 1, 0)
        let _ = data.withUnsafeBytes { ptr in
            Darwin.send(tcpSock, ptr.baseAddress, data.count, 0)
        }
    }

    private func recvTCPMessage() -> Data? {
        var lenBuf = [UInt8](repeating: 0, count: 4)
        guard recvAll(tcpSock, &lenBuf, 4) else { return nil }
        let length = Int(Data(lenBuf).loadBigEndian(at: 0, as: UInt32.self))
        var buf = [UInt8](repeating: 0, count: length)
        guard recvAll(tcpSock, &buf, length) else { return nil }
        return Data(buf)
    }

    private func sendInput(type: UInt8, data: Data) {
        let sock = tcpSock
        sendQueue.async {
            var msg = Data()
            msg.append(BRDPMessageType.input.rawValue)
            msg.append(type)
            msg.append(data)
            var length = UInt32(msg.count).bigEndian
            Darwin.send(sock, &length, 4, 0)
            let _ = msg.withUnsafeBytes { ptr in
                Darwin.send(sock, ptr.baseAddress, msg.count, 0)
            }
        }
    }

    private var lastKeyframeReqTime: TimeInterval = 0

    private func sendKeyframeRequest() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastKeyframeReqTime > 1.0 else { return }
        lastKeyframeReqTime = now
        let sock = tcpSock
        sendQueue.async {
            var length = UInt32(1).bigEndian
            var msgType = BRDPMessageType.keyframeReq.rawValue
            Darwin.send(sock, &length, 4, 0)
            Darwin.send(sock, &msgType, 1, 0)
        }
    }

    private func sendDisconnect() {
        var length = UInt32(1).bigEndian
        var msgType = BRDPMessageType.disconnect.rawValue
        Darwin.send(tcpSock, &length, 4, 0)
        Darwin.send(tcpSock, &msgType, 1, 0)
    }

    private func recvAll(_ sock: Int32, _ buf: UnsafeMutablePointer<UInt8>, _ n: Int) -> Bool {
        var total = 0
        while total < n {
            let r = recv(sock, buf + total, n - total, 0)
            if r <= 0 { return false }
            total += r
        }
        return true
    }

    // MARK: UDP

    private func setupUDP(serverUDPPort: UInt16) {
        udpSock = socket(AF_INET, SOCK_DGRAM, 0)
        var bufSize: Int32 = 8 * 1024 * 1024
        setsockopt(udpSock, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = INADDR_ANY.bigEndian
        let _ = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(udpSock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    private func sendUDPRegistration(serverUDPPort: UInt16) {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = serverUDPPort.bigEndian
        inet_pton(AF_INET, host, &addr.sin_addr)

        var reg: [UInt8] = [0xBD, 0x01, 0xFF, 0x00]
        let _ = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(udpSock, &reg, 4, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    private func receiveLoop(assembler: FrameAssembler, decoder: VTVideoDecoder) {
        var buffer = [UInt8](repeating: 0, count: 2000)
        let decodeQueue = DispatchQueue(label: "brdp.decode", qos: .userInteractive)
        let decodeSem = DispatchSemaphore(value: 1)
        var pktCount = 0
        var frmCount = 0
        var decCount = 0
        var dropCount = 0
        var lastStat = ProcessInfo.processInfo.systemUptime

        while running {
            let n = recv(udpSock, &buffer, buffer.count, 0)
            guard n > BRDPConstants.headerSize else { continue }
            let data = Data(buffer[0..<n])
            guard let pkt = BRDPVideoPacket(from: data) else { continue }
            pktCount += 1

            if let (frame, _) = assembler.addPacket(pkt) {
                frmCount += 1
                if decodeSem.wait(timeout: .now()) == .success {
                    decCount += 1
                    decodeQueue.async {
                        decoder.processFrame(frame)
                        decodeSem.signal()
                    }
                } else {
                    dropCount += 1
                }
            }

            let now = ProcessInfo.processInfo.systemUptime
            if now - lastStat >= 2.0 {
                print("  [client] pkts:\(pktCount)/2s assembled:\(frmCount) decoded:\(decCount) dropped:\(dropCount)")
                pktCount = 0; frmCount = 0; decCount = 0; dropCount = 0
                lastStat = now
            }
        }
    }
}

enum BRDPError: LocalizedError {
    case connectionFailed, invalidHost, handshakeFailed
    var errorDescription: String? {
        switch self {
        case .connectionFailed: return "Cannot connect to BRDP server"
        case .invalidHost: return "Invalid host address"
        case .handshakeFailed: return "BRDP handshake failed"
        }
    }
}
