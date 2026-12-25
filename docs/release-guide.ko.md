# VJDeck 버전 올리기와 릴리스 배포

macOS 앱 버전은 [`scripts/release.sh`](../scripts/release.sh)로 올립니다. 배포할 버전의 변경 이력을 먼저 작성하고 `main`에 반영한 뒤, [전체 테스트](#전체-테스트)를 통과시키고 미리보기를 확인한 다음 릴리스를 실행하세요.

실제 실행은 버전 변경, Release 빌드, 커밋과 태그 푸시, 공개 GitHub Release 업로드까지 한 번에 수행합니다. `--dry-run`은 파일을 바꾸거나 배포하지 않고 예정된 버전과 파일 이름을 보여줍니다.

## 올릴 버전 선택

현재 버전이 `1.5.4`인 경우의 예입니다. 아래 명령 중 배포할 버전에 맞는 하나를 사용하세요.

| 명령 | 결과 버전 | 용도 |
| --- | --- | --- |
| `scripts/release.sh patch` | `1.5.5` | 버그 수정과 작은 개선 |
| `scripts/release.sh minor` | `1.6.0` | 기능 추가 |
| `scripts/release.sh major` | `2.0.0` | 큰 변경 |
| `scripts/release.sh 1.6.2` | `1.6.2` | 버전을 직접 지정 |

버전은 `숫자.숫자.숫자` 형식이어야 하며 현재 버전보다 커야 합니다. 각 숫자에는 불필요한 앞자리 `0`을 붙이지 않습니다. `1.6.0-b1` 같은 사전 릴리스 형식은 지원하지 않습니다. 베타는 [베타 배포](#베타-배포)를 따르세요.

현재 버전은 저장소 루트에서 확인합니다.

```bash
/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist
/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Resources/Info.plist
```

두 값은 같아야 합니다. 릴리스 스크립트가 두 값을 함께 변경하므로 배포 전에 `Info.plist`를 다음 버전으로 미리 올릴 필요는 없습니다.

## 처음 배포할 때 준비

[빌드 환경](../README.md#빌드)에 맞는 Apple Silicon Mac, Xcode 27.3 이상과 XcodeGen 2.40 이상이 필요합니다. GitHub CLI도 설치하고 로그인합니다.

```bash
brew install gh xcodegen
gh auth login
gh auth status
```

현재 계정과 인증 토큰에는 이 저장소의 `origin`에 `main`과 태그를 푸시할 권한, 배포 저장소 `vjdeck/app`과 CEF 저장소 `vjdeck/cef`에 릴리스를 만들고 파일을 올릴 권한이 필요합니다. CEF 업데이트 부품은 `vjdeck/cef`에 올라가므로, 앱이 로그인 없이 받을 수 있게 이 저장소가 공개 상태여야 합니다. `main`의 보호 규칙이 직접 푸시를 막으면 스크립트의 버전 커밋 푸시도 실패합니다.

최초 빌드 준비 명령은 다음과 같습니다.

```bash
./scripts/bootstrap.sh
xcodegen generate
```

생성된 프로젝트에 변경이 있으면 앱 변경사항과 함께 커밋하고 `main`에 반영합니다.

## 변경 이력 작성

`CHANGELOG.md`의 맨 위에 배포할 버전의 섹션을 추가합니다. `1.5.5`를 배포한다면 다음과 같이 작성합니다.

```markdown
## [1.5.5] - 2026-10-09

### 추가
- 앱 종료 시 새 버전을 설치하는 자동 업데이트 기능 추가

### 수정
- 업데이트 설치 중 기존 앱이 손상될 수 있는 문제 수정
```

날짜와 내용은 실제 배포에 맞게 작성하세요. `patch`를 사용할 때도 다음 버전 번호에 맞는 섹션이 있어야 합니다. 스크립트는 이 섹션의 본문을 GitHub 릴리스 노트로 사용하며, 섹션이 없거나 본문이 비어 있으면 미리보기 단계부터 중단합니다.

앱 변경사항과 변경 이력을 커밋하고 `main`에 병합합니다. 버전 변경 커밋은 릴리스 스크립트가 따로 만듭니다.

## 전체 테스트

PR에서는 수정과 관련된 테스트만 돌리므로, 전체 테스트는 릴리스 직전에 배포할 커밋에서 돌립니다. 저장소 루트에서 최신 `main`으로 이동합니다. 작업 중인 변경사항은 먼저 커밋해 두세요.

```bash
git switch main
git pull --ff-only origin main
git status --short
```

`git status --short`에 출력이 없어야 합니다. 이 커밋에서 [testing.md](testing.md)의 명령으로 Debug와 Release 전체 테스트를 돌립니다.

CI는 푸시와 PR에서 테스트를 빌드만 하고 돌리지 않습니다. 다른 환경에서도 확인하려면 CI의 전체 테스트를 직접 시작합니다. 이 결과가 로컬 전체 테스트를 대신하지는 않습니다.

```bash
gh workflow run clean-build.yml -R vjdeck/app --ref main
```

실패한 테스트가 있으면 릴리스하지 않습니다. PR로 고쳐 `main`에 병합한 뒤 새 커밋에서 전체 테스트를 다시 돌리고, 모두 통과하면 배포합니다. `scripts/release.sh`는 테스트를 돌리거나 결과를 확인하지 않습니다.

## 미리보기와 실제 배포

전체 테스트를 통과한 커밋에서 이어서 진행합니다. 그 사이 `main`이 바뀌었으면 새 커밋에서 전체 테스트를 다시 돌립니다. 스크립트는 추적 파일의 수정과 추적되지 않은 파일이 있는지 확인하고, 로컬 `main`과 `origin/main`이 같은 커밋인지 검사합니다.

다음 버전과 배포 파일 이름을 미리 확인합니다.

```bash
scripts/release.sh patch --dry-run
```

미리보기에는 다음 버전, 커밋 메시지, 태그, 공개 릴리스 주소와 첨부 파일 이름이 나옵니다. 미리보기는 로그인 상태, 쓰기 권한, 브랜치 상태나 빌드 성공 여부까지 검사하지 않습니다.

예정된 버전이 맞으면 같은 명령에서 `--dry-run`을 제거합니다.

```bash
scripts/release.sh patch
```

버전을 직접 지정할 때는 다음과 같이 실행합니다.

```bash
scripts/release.sh 1.6.0 --dry-run
scripts/release.sh 1.6.0
```

실제 실행은 다음 순서로 진행됩니다.

1. 로그인, 배포 저장소 쓰기 권한, 깨끗한 `main`, 원격과의 일치, 태그와 릴리스 중복을 검사합니다.
2. `Resources/Info.plist`의 두 버전 값을 변경합니다.
3. `scripts/build-dmg.sh`로 arm64 Release 앱을 빌드하고 ad-hoc 서명을 검증한 뒤 DMG를 만듭니다.
4. 자동 업데이트용 ZIP을 만듭니다. 전체 ZIP과 함께, 잘 바뀌지 않는 부품(CEF, Deno)을 뺀 슬림 ZIP과 부품 목록 JSON도 만듭니다. 부품 ZIP은 앱 릴리스에 올리지 않습니다. 목록에는 부품마다 받을 주소가 들어갑니다.
   - CEF: `vjdeck/cef`의 `cef-<CDHash 앞 12자리>` 릴리스. 그 릴리스에 `CEF.zip`이 없을 때만 만들어 올리며, 버전 커밋 전에 올립니다. 이미 있으면 다시 올리지 않습니다. 저장소의 Latest 표시는 CEF 엔진 빌드 릴리스에 남도록 부품 릴리스는 Latest로 표시하지 않습니다.
   - Deno: Deno 공식 릴리스의 `deno-aarch64-apple-darwin.zip`. 앱은 Deno Land의 서명을 그대로 유지한 Deno를 담고 있습니다(`scripts/build-dmg.sh`). 앱 안의 Deno가 `scripts/fetch-web-tools.sh`에 고정된 파일과 다르면 커밋 전에 멈춥니다.
5. `scripts/build-dmg.sh --arch x86_64`로 인텔 Mac용 앱을 따로 빌드해 `VJDeck-Intel.dmg`와 전체 ZIP을 만듭니다. 유니버설 앱이 아니라 x86_64만 담은 별도 앱이며, 웹 브라우저(CEF)가 없고 x86_64용 FFmpeg(`.ffmpeg/x86_64`)와 Deno(`.web-tools/bin-x86_64`)가 들어갑니다. 앱이나 그 안의 FFmpeg·Deno에 x86_64 코드가 없거나 CEF가 들어 있으면 커밋 전에 멈춥니다.
6. `Bump version to vVERSION` 커밋과 `vVERSION` 태그를 만들고 이 저장소의 `origin`에 함께 푸시합니다.
7. `vjdeck/app`에 공개 릴리스를 만들고 DMG, ZIP 파일들과 변경 이력을 올립니다.

1.9.0까지는 같은 릴리스를 `vjdeck/site`에도 올렸습니다. 1.8.0 이하 앱은 그 저장소에서 업데이트를 확인하며, 그곳의 마지막 릴리스인 v1.9.0으로 업데이트된 뒤부터 `vjdeck/app`을 확인합니다. 그 뒤 릴리스는 `vjdeck/app`에만 올립니다. `vjdeck/site`의 v1.9.0 릴리스는 지우지 마세요.

버전만 변경하고 멈추는 실행 옵션은 없습니다. 실제 명령은 공개 배포까지 진행합니다.

## 배포 결과 확인

`1.5.5`를 배포한 경우 생성 파일은 다음과 같습니다.

| 경로 | 용도 |
| --- | --- |
| `build/release/VJDeck.dmg` | 사용자가 직접 설치할 파일 |
| `build/release/VJDeck-1.5.5.zip` | 자동 업데이트용 전체 앱. 기존 앱과 부품 방식이 실패했을 때 사용 |
| `build/release/VJDeck-1.5.5-slim.zip` | CEF와 Deno를 뺀 앱 |
| `build/release/VJDeck-1.5.5-components.json` | 부품 목록: 번들 안 경로, 코드 서명 해시(CDHash), 부품 ZIP 이름과 받을 주소 |
| `build/release/VJDeck-Intel.dmg` | 인텔 Mac 사용자가 직접 설치할 파일 |
| `build/release/VJDeck-1.5.5-x86_64.zip` | 인텔 앱의 자동 업데이트용 전체 앱. 인텔 앱은 부품 방식 없이 이 파일만 받습니다 |
| `build/release/notes-1.5.5.md` | GitHub에 올린 릴리스 노트 |
| `build/DerivedData/Build/Products/Release/VJDeck.app` | 빌드한 앱 |
| `build/DerivedData-x86_64/Build/Products/Release/VJDeck.app` | 빌드한 인텔 앱 |

성공하면 마지막에 `Published https://github.com/vjdeck/app/releases/tag/v1.5.5`가 출력됩니다. 공개 릴리스의 파일과 태그를 확인합니다.

```bash
gh release view v1.5.5 -R vjdeck/app
git show --stat v1.5.5
git status --short
```

공개 릴리스에는 위 표의 DMG와 ZIP, JSON 파일이 모두 있어야 합니다. ZIP 안의 앱 이름은 `VJDeck.app`, 앱 버전은 `1.5.5`, 번들 ID는 `com.bada.VJDeck`이어야 합니다. 이 이름과 값은 스크립트와 빌드 설정이 맞추므로 수동으로 바꾸지 않습니다.

자동 업데이트 기능이 포함된 Release 앱은 실행할 때 새 버전을 확인합니다. `/Applications` 또는 `~/Applications` 바로 아래의 쓰기 가능한 설치본은 새 버전을 다운로드하고, 종료할 때 설치하거나 Settings → General → Restart to Update로 설치합니다. 설치가 불가능하거나 실패하면 수동 다운로드 링크를 표시합니다. Settings → General → Automatic Updates를 끄면 새 버전을 자동으로 받지 않고 수동 다운로드 링크만 표시합니다.

부품 목록 JSON이 있는 릴리스는 슬림 ZIP을 받습니다. 부품마다 설치된 앱의 사본이 서명 검사를 통과하고 CDHash가 목록과 같으면 그 사본을 복사하고, 다르면 목록의 주소에서 부품 ZIP을 받습니다. 주소는 `github.com/vjdeck/` 아래와 Deno 공식 릴리스만 허용합니다. 1.11 이하 앱은 부품 ZIP을 앱 릴리스에서 찾으므로, 부품이 바뀐 업데이트에서는 전체 ZIP을 받습니다. `vjdeck/cef`의 `cef-<해시>` 부품 릴리스는 과거 릴리스의 목록이 가리키므로 지우지 마세요. 조립한 앱도 전체 ZIP과 같은 검사를 거치고, 어느 단계든 실패하면 전체 ZIP을 받습니다. 앱의 서명이 부품의 CDHash를 기록하므로, 다른 빌드의 부품으로는 조립한 앱이 서명 검사를 통과하지 못합니다. 부품이 바뀌지 않은 업데이트는 슬림 ZIP만 받습니다(1.11.0 기준 약 240MB → 68MB).

이 기능이 없는 기존 앱은 자동 업데이트 기능이 포함된 버전을 한 번 수동으로 설치해야 합니다. 개발 빌드 폴더에서 실행하는 Release 앱은 자동 교체되지 않습니다.

중단된 다운로드와 설치 작업은 다음 앱 실행에서 정리합니다. 앱·도우미·복사 프로세스의 소유 기록을 확인하므로 실행 중인 작업은 보존하며, 정리 대상은 기록이 있는 캐시와 해당 설치본의 스테이징 폴더입니다. 도우미 초기화가 실패한 경우에도 기존 앱이 종료된 뒤에 재실행합니다.

## 베타 배포

베타는 `scripts/release.sh`가 아니라 직접 빌드해 `vjdeck/app`에 prerelease로 올립니다. 베타도 올리기 직전에 [전체 테스트](#전체-테스트)를 통과해야 합니다. Beta 채널의 앱은 prerelease를 포함한 모든 릴리스에서 버전이 가장 높은 것으로 자동 업데이트합니다. Stable 채널의 앱은 prerelease와 접미사가 붙은 버전을 무시합니다.

자동 업데이트가 되려면 다음이 모두 맞아야 합니다. `1.11.0-b5`의 예입니다.

| 항목 | 값 |
| --- | --- |
| 앱의 `CFBundleShortVersionString` | `1.11.0-b5`. 접미사(`-b5`)가 있어야 베타 빌드로 인식합니다 |
| 태그 | `v1.11.0-b5` |
| 첨부 파일 | `VJDeck-1.11.0-b5.zip`. 인텔 앱은 `VJDeck-1.11.0-b5-x86_64.zip`이 있을 때만 이 베타를 받습니다 |
| 릴리스 종류 | prerelease |

- 확정되지 않은 기능(`BetaFeature`)은 버전에 접미사가 있는 빌드에서만 켜집니다. 따로 바꿀 플래그는 없습니다. 정식 릴리스 노트에는 이 기능을 넣지 마세요.
- 버전은 `1.11.0-b4` < `1.11.0-b10` < `1.11.0` 순서로 비교합니다. `1.11.0`이 나오면 베타 사용자도 `1.11.0`으로 업데이트됩니다.
- 베타를 응용 프로그램 폴더(`/Applications`, `~/Applications`)에 설치해 실행하면 채널이 Beta로 바뀌어 저장되며, 베타가 설치되어 있는 동안은 Stable로 바꿀 수 없습니다. DMG나 빌드 폴더에서 실행만 한 베타는 설치된 앱의 채널을 바꾸지 않습니다. 정식 버전으로 업데이트된 뒤에도 Beta에 남으므로, Stable로 돌아가려면 사용자가 Settings → General → Channel에서 직접 바꿔야 합니다.
- 채널 기능이 없던 `1.11.0-b4` 이하 베타는 자동 업데이트되지 않습니다. 새 베타를 한 번 직접 설치해야 합니다.

## 중간에 실패했을 때 복구

먼저 오류 원인을 해결한 뒤, 스크립트가 출력한 복구 명령을 사용합니다. `patch`를 다시 실행하기 전에 버전 커밋과 태그가 이미 생겼는지 확인하세요.

### 버전 커밋 전 실패

권한이나 변경 이력 검사 실패는 버전을 변경하기 전에 중단됩니다. 빌드나 패키징이 실패하면 스크립트는 `Info.plist`를 원래 상태로 복원합니다. 원인을 해결한 뒤 같은 릴리스 명령을 다시 실행합니다.

### 버전 커밋 후 실패

로컬 버전 커밋과 생성된 배포 파일을 유지하며, 다음 실행은 이미 올라간 버전이나 태그 때문에 중단될 수 있습니다. 기존 결과물로 배포를 마무리합니다.

아래는 `1.5.5`에 대한 예입니다. 실제 복구에는 스크립트가 출력한 버전과 경로를 사용하세요.

태그 생성 단계에서 실패해 태그가 없는 경우에만 태그를 만듭니다.

```bash
git tag -a v1.5.5 -m 'VJDeck v1.5.5'
```

푸시 단계에서 실패했다면 권한이나 네트워크 문제를 해결하고 다시 푸시합니다.

```bash
git push --atomic origin main v1.5.5
```

공개 릴리스가 아직 없으면 준비된 파일로 릴리스를 만듭니다. 스크립트가 필요한 명령을 출력합니다.

```bash
gh release create v1.5.5 \
  build/release/VJDeck.dmg build/release/VJDeck-1.5.5.zip \
  build/release/VJDeck-1.5.5-slim.zip build/release/VJDeck-1.5.5-components.json \
  build/release/VJDeck-Intel.dmg build/release/VJDeck-1.5.5-x86_64.zip \
  -R vjdeck/app --title v1.5.5 \
  --notes-file build/release/notes-1.5.5.md
```

릴리스는 생성됐지만 파일 업로드가 덜 끝났다면 첨부 파일과 노트를 다시 올립니다. `--clobber`는 해당 릴리스에서 이름이 같은 첨부 파일을 교체합니다.

```bash
gh release upload v1.5.5 \
  build/release/VJDeck.dmg build/release/VJDeck-1.5.5.zip \
  build/release/VJDeck-1.5.5-slim.zip build/release/VJDeck-1.5.5-components.json \
  build/release/VJDeck-Intel.dmg build/release/VJDeck-1.5.5-x86_64.zip \
  -R vjdeck/app --clobber
gh release edit v1.5.5 -R vjdeck/app --title v1.5.5 \
  --notes-file build/release/notes-1.5.5.md
```

배포가 완료된 버전은 수정 내용을 더하더라도 같은 번호로 다시 배포하지 않고 새 버전으로 올립니다. 이미 설치한 앱은 같은 버전을 새 업데이트로 판단하지 않습니다.
