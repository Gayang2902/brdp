# BRDP — Blazing Remote Desktop Protocol

macOS에서 Windows 호스트로의 초고속 원격 접속 도구.
WireGuard VPN 터널 위에서 커스텀 UDP 프로토콜(BRDP) 또는 RDP로 연결.

## 요구사항

### macOS (클라이언트)
- macOS 13+
- Swift 5.9+
- Homebrew

### Windows (서버)
- Python 3.10+
- pip

## 설치

### 1. macOS 클라이언트 빌드

```bash
cd brdp
swift build -c release

# 바이너리를 PATH에 복사 (선택)
cp .build/release/brdp /usr/local/bin/
```

### 2. 의존성 설치

```bash
brdp setup --install
```

자동으로 설치되는 항목:
- `wireguard-tools` — WireGuard 터널 관리 (wg, wg-quick)
- `freerdp` — RDP 폴백용 (xfreerdp)

### 3. Windows 서버 설치

Windows 호스트에서:

```powershell
# 서버 파일 복사 후
cd server
pip install -r requirements.txt
```

NVIDIA GPU가 있으면 NVENC 하드웨어 인코딩이 자동 활성화됨.
없으면 libx264(CPU)로 폴백.

## WireGuard 설정

양쪽 호스트에 WireGuard를 먼저 구성해야 함.

### Windows 호스트 (피어)

1. [WireGuard for Windows](https://www.wireguard.com/install/) 설치
2. 새 터널 추가 → 키 자동 생성
3. 설정 예시:

```ini
[Interface]
PrivateKey = <Windows 개인키>
Address = 10.0.0.1/24
ListenPort = 51820

[Peer]
PublicKey = <macOS 공개키>
AllowedIPs = 10.0.0.2/32
```

4. 터널 활성화

### macOS 클라이언트 (피어)

프로필 생성 시 자동 구성됨 (`brdp profile add` 참고).

## 프로필 생성

### 대화형 생성

```bash
brdp profile add mypc
```

순서대로 입력:
1. **WireGuard** — 키 생성, 피어 공개키, 엔드포인트, 주소
2. **RDP** — 호스트 IP, 포트, 사용자, 해상도, 성능
3. **BRDP** — 커스텀 프로토콜 활성화 여부, 포트

### 기존 WireGuard 설정 가져오기

```bash
brdp profile import mypc \
  --wg-config ~/wg-client.conf \
  --host 10.0.0.1 \
  --username admin
```

### 프로필 관리

```bash
brdp profile list          # 목록
brdp profile show mypc     # 상세 (JSON)
brdp profile remove mypc   # 삭제
```

## 접속

### BRDP 커스텀 프로토콜 (권장)

Windows에서 서버 먼저 실행:

```powershell
python brdp_server.py --fps 60 --bitrate 15000000
```

macOS에서 접속:

```bash
brdp connect mypc
```

자동 흐름: WireGuard 터널 UP → 연결 확인 → BRDP 뷰어 실행 → 종료 시 터널 DOWN

### RDP 모드 (폴백)

Windows Remote Desktop을 켜둔 상태에서:

```bash
brdp connect mypc --rdp
```

### 옵션

```bash
brdp connect mypc --no-tunnel     # VPN 없이 직접 연결
brdp connect mypc --keep-tunnel   # 종료 후에도 터널 유지
brdp connect mypc --dry-run       # 실행 명령만 출력
```

## WireGuard 터널 수동 관리

```bash
brdp tunnel up mypc       # 터널 시작
brdp tunnel down mypc     # 터널 종료
brdp tunnel status        # 상태 확인
```

## 서버 옵션

```bash
python brdp_server.py \
  --bind 0.0.0.0 \        # 바인드 주소
  --port 9870 \            # TCP 제어 포트
  --video-port 9871 \      # UDP 비디오 포트
  --fps 60 \               # 목표 FPS
  --bitrate 20000000 \     # 비트레이트 (20Mbps)
  --monitor 0 \            # 모니터 인덱스
  -v                       # 디버그 로그
```

## 성능 튜닝

### 네트워크
- WireGuard MTU: 기본 1420 (변경 불필요)
- UDP 프래그먼트: 1300바이트 (MTU 내 수용)
- TCP_NODELAY 활성화 (입력 지연 최소화)

### 비디오 인코딩 우선순위
| 인코더 | 타입 | 지연 |
|--------|------|------|
| h264_nvenc | NVIDIA GPU | ~2ms |
| h264_amf | AMD GPU | ~3ms |
| h264_videotoolbox | Apple Silicon | ~3ms |
| libx264 ultrafast | CPU | ~8ms |

### RDP 성능 프로필
- **ultra** — 배경화면/테마/애니메이션 모두 비활성화, 최대 속도
- **high** — 폰트 스무딩만 활성화
- **balanced** — 테마 활성화
- **quality** — 모든 시각효과 활성화

## 프로젝트 구조

```
brdp/
├── Package.swift
├── Sources/brdp/
│   ├── BRDP.swift              # CLI 진입점
│   ├── Shell.swift             # 프로세스 실행 유틸
│   ├── Profile.swift           # 프로필 모델 (WG + RDP + BRDP)
│   ├── WireGuard.swift         # WireGuard 터널 관리
│   ├── RDPClient.swift         # FreeRDP 래퍼 (폴백)
│   ├── BRDPProtocol.swift      # 커스텀 UDP 프로토콜 정의
│   ├── BRDPViewer.swift        # 네이티브 뷰어 (VideoToolbox + AppKit)
│   ├── ConnectCommand.swift    # 듀얼모드 연결
│   ├── ProfileCommand.swift    # 프로필 CRUD
│   ├── TunnelCommand.swift     # 터널 관리
│   └── SetupCommand.swift      # 의존성 설치
└── server/
    ├── requirements.txt
    └── brdp_server.py          # Windows 서버
```

## 프로토콜 명세

### 비디오 패킷 (UDP)

```
Offset  Size  Field
0       2     Magic (0xBD 0x01)
2       1     Flags (bit0=keyframe, bit1=end_of_frame)
3       1     Reserved
4       4     Frame ID (uint32 BE)
8       2     Fragment Index (uint16 BE)
10      2     Fragment Count (uint16 BE)
12      4     Timestamp ms (uint32 BE)
16      N     H.264 payload (Annex B)
```

### 제어 메시지 (TCP)

```
Offset  Size  Field
0       4     Message length (uint32 BE)
4       1     Message type
5       N     Payload

Types: 0x01=handshake_req, 0x02=handshake_rsp,
       0x03=input, 0x05=ping, 0x06=pong, 0x07=disconnect
```

### 입력 이벤트 (TCP, type=0x03)

```
Offset  Size  Field
0       1     Input type
1       N     Data

0x01 mouse_move:   2B x + 2B y (normalized 0-65535)
0x02 mouse_button: 1B button + 1B state
0x03 mouse_scroll: 2B dx + 2B dy
0x04 key_down:     2B macOS keycode
0x05 key_up:       2B macOS keycode
```
