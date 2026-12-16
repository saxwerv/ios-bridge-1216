## 1. 在 macOS runner 上构建 unsigned IPA

工程使用共享的 `XingheBridge` scheme：

```bash
set -euo pipefail
cd ios-bridge

DERIVED_DATA="$RUNNER_TEMP/XingheBridgeDerivedData"
APP="$DERIVED_DATA/Build/Products/Release-iphoneos/XingheBridge.app"

xcodebuild \
  -project XingheBridge.xcodeproj \
  -scheme XingheBridge \
  -configuration Release \
  -sdk iphoneos \
  -derivedDataPath "$DERIVED_DATA" \
  MARKETING_VERSION="1.0.0" \
  CURRENT_PROJECT_VERSION="${GITHUB_RUN_NUMBER}" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGN_ENTITLEMENTS="" \
  DEVELOPMENT_TEAM="" \
  PROVISIONING_PROFILE_SPECIFIER="" \
  clean build

test -d "$APP"
```

## 2. 打包 Payload/XingheBridge.app 为 IPA

```bash
IPA="$RUNNER_TEMP/XingheBridge-unsigned.ipa"
STAGE="$RUNNER_TEMP/XingheBridgeIPA"

rm -rf "$STAGE" "$IPA"
mkdir -p "$STAGE/Payload"
cp -R "$APP" "$STAGE/Payload/XingheBridge.app"

(
  cd "$STAGE"
  /usr/bin/ditto -c -k --sequesterRsrc --keepParent Payload "$IPA"
)

test -f "$IPA"
```

## 3. 必须覆盖的版本与签名参数

- `MARKETING_VERSION`：必须显式传入，建议 `1.0.0`；`Info.plist` 的 `CFBundleShortVersionString` 使用该值。
- `CURRENT_PROJECT_VERSION`：必须显式传入且每次构建递增，CI 使用 `${GITHUB_RUN_NUMBER}`；`Info.plist` 的 `CFBundleVersion` 使用该值。
- `CODE_SIGNING_ALLOWED=NO`、`CODE_SIGNING_REQUIRED=NO`：关闭代码签名。
- `CODE_SIGN_IDENTITY=""`、`CODE_SIGN_ENTITLEMENTS=""`、`DEVELOPMENT_TEAM=""`、`PROVISIONING_PROFILE_SPECIFIER=""`：清空证书、entitlements、Team 和描述文件，避免 runner 查找签名材料。

## 4. 需要上传的 artifact

- artifact 名称：`XingheBridge-unsigned-ipa`
- 上传路径：`${{ runner.temp }}/XingheBridge-unsigned.ipa`
- 建议设置 `if-no-files-found: error`

## 5. 扩展 Bundle ID 必须带签名团队前缀

`poki-setup sign --team <TEAM>` 会给主 App 和每个 appex 的 bundle id
各追加一次 `.<TEAM>`。iOS 要求 appex 的最终 bundle id 以主 App 最终
bundle id 加 `.` 开头，因此 unsigned 工程里的扩展 ID 必须已经包含团队：

```text
unsigned main:      com.example.xinghebridge
unsigned share:     com.example.xinghebridge.33M6VVVWZ5.share
signed main:        com.example.xinghebridge.33M6VVVWZ5
signed share:       com.example.xinghebridge.33M6VVVWZ5.share.33M6VVVWZ5
```

工程用 `XHBR_SIGN_TEAM` 维护这个值；它必须与 `poki-setup sign --team`
一致。缺少前缀时签名仍会成功，但安装会报
`IXErrorDomain Code=2 / Failed to set app extension placeholders`。
签名用 `work/app/scripts/sign-xinghebridge.ps1`，不要用去扩展的
`noext` 包验收分享面板。

已经签好的 IPA 用
`pymobiledevice3 apps install --developer --udid <UDID> <signed.ipa>` 安装；
不要再走 `poki-setup install --ipa`，它会把已签名包再签一次并再次追加
team，触发 `IXErrorDomain Code=2`。
