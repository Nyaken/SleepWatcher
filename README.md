<p align="center">
  <img src="design/app-a.png" width="160" alt="SleepWatcher 아이콘. 외장 디스크 위에 초승달이 떠 있다">
</p>

<h1 align="center">SleepWatcher</h1>

<p align="center">Mac이 잠자거나 종료될 때 외장 디스크를 자동으로 언마운트하는 메뉴바 앱</p>

외장 디스크를 꽂아 둔 채 Mac을 재우면 "디스크가 올바르게 추출되지 않음" 경고가 뜨거나 파일이 손상될 수 있습니다. SleepWatcher는 잠들기 전에 디스크를 언마운트하고, 깨어나면 다시 마운트합니다.

## 기능

- **잠자기**: 외장 디스크를 언마운트할 때까지 잠자기를 잠시 늦추고, 깨어나면 다시 마운트합니다.
- **시스템 종료·재시동**: 언마운트한 뒤 앱이 종료됩니다. 로그아웃이나 일반 앱 종료 때는 디스크를 건드리지 않습니다.
- **수동 추출**: 메뉴바에서 디스크별로, 또는 한꺼번에 추출합니다.
- **강제 언마운트 없음**: 사용 중인 디스크는 그대로 두고, 어떤 프로세스가 쓰고 있는지 알려 줍니다.
- **잠든 동안의 재마운트 방지**: Mac이 잠자는 중 잠깐 깨어나도 디스크가 다시 마운트되지 않게 막습니다.

내장 디스크와 디스크 이미지(DMG)는 대상이 아닙니다.

## 요구 사항

- Apple Silicon Mac
- macOS 13 이상 (실제로 확인한 버전은 macOS 27입니다)

## 설치

1. [Releases](https://github.com/Nyaken/SleepWatcher/releases)에서 `SleepWatcher-1.0.zip`을 내려받아 압축을 풉니다.
2. `SleepWatcher.app`을 응용 프로그램 폴더로 옮겨 실행합니다.
3. Apple 공증을 받지 않은 앱이라 처음에는 macOS가 실행을 막습니다. **시스템 설정 > 개인정보 보호 및 보안**에서 SleepWatcher 옆의 **그래도 열기**를 누릅니다. 한 번만 하면 됩니다.

### 직접 빌드하기

Xcode Command Line Tools가 필요합니다(`xcode-select --install`).

```sh
git clone https://github.com/Nyaken/SleepWatcher.git
cd SleepWatcher
./build.sh
cp -R build/SleepWatcher.app /Applications/
open /Applications/SleepWatcher.app
```

### 로그인할 때 자동으로 켜기

메뉴에서 **로그인 시 자동 실행**을 켜 두면 재시동한 뒤에도 계속 동작합니다.

## 메뉴

```
Samsung_T5 추출
모두 추출
──────────────────────
언마운트 대기 시간  ▸  최대 10초 / 최대 20초 / 최대 27초
로그인 시 자동 실행
종료
```

**언마운트 대기 시간**은 언마운트가 끝나기를 기다리는 최대 시간이며 기본값은 27초입니다. 먼저 끝나면 바로 잠듭니다. macOS가 30초까지만 기다려 주기 때문에 더 긴 값은 없습니다.

문제가 생기면 아이콘의 달이 느낌표로 바뀌고, 메뉴 맨 위에 이유가 표시됩니다.

## 알아둘 점

- **암호화된 APFS 디스크**는 언마운트하면 잠깁니다. 깨어난 뒤 Finder나 디스크 유틸리티에서 직접 잠금을 풀어야 합니다.
- **시스템을 종료할 때** 다른 앱이 외장 디스크에 저장하는 중이면 저장이 실패할 수 있습니다. 먼저 저장한 뒤 종료하세요.
- **시스템 종료를 취소하면** SleepWatcher는 이미 꺼진 상태일 수 있습니다. 다시 실행하세요.
- 대기 시간 안에 언마운트가 끝나지 않으면 디스크가 마운트된 채 잠들 수 있습니다.

실제 잠자기는 Samsung T5(ExFAT)로 확인했습니다. 시스템 종료와 잠든 동안의 재마운트 방지는 디스크 이미지를 이용한 모의 시험으로만 확인했습니다.

## 동작 기록 보기

```sh
/usr/bin/log show --last 1h --predicate 'subsystem == "com.moabom-lab.SleepWatcher"'
```

`언마운트 대상 1, 실패 0`처럼 나오면 정상입니다.

## 개발

| 경로 | 내용 |
| --- | --- |
| `Sources/Disks.swift` | 외장 볼륨 판별, 언마운트, 추출, 재마운트 |
| `Sources/main.swift` | 메뉴바, 전원 알림, 종료 처리 |
| `Resources/` | 앱 아이콘과 메뉴바 아이콘 |
| `Tests/`, `test.sh` | 자동 시험 |

외부 라이브러리나 Xcode 프로젝트 없이 `swiftc`로 빌드합니다.

```sh
./test.sh
```

시험은 임시 디스크 이미지를 만들어 그 볼륨만 대상으로 합니다. 연결된 실제 디스크는 건드리지 않고, Mac을 재우거나 종료하지도 않습니다. `build/`의 앱을 새로 빌드하므로, 그 앱이 실행 중이면 먼저 종료하세요.

## 라이선스

[MIT](LICENSE)
