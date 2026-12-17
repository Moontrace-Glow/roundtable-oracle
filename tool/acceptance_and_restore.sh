#!/usr/bin/env bash
# 真机验收 + 自动复原。
#
# 为什么需要这个脚本：
#   `flutter test integration_test/...` 会**重新构建并安装一份 Dart 入口
#   指向测试文件的 APK**。该文件的 main() 里没有 runApp()，所以：
#     - 加 --no-uninstall  → App 留在手机上，但一打开就是**白屏**
#     - 不加 --no-uninstall → App 直接被 adb uninstall 删掉，图标消失
#   两条路都会把「装在自己手机上的可用 App」破坏掉，只是表现不同。
#
#   手工跑验收后必须「重新构建正常包并重装」，这一步很容易忘。
#   本脚本把这件事变成默认动作：验收完自动复原，不需要记。
#
# 用法：bash tool/acceptance_and_restore.sh [设备序列号]
#   设备序列号不传时用 ANDROID_SERIAL 环境变量或 adb 自动选唯一在线设备。
set -uo pipefail

FLUTTER="${FLUTTER:-$(command -v flutter || echo flutter)}"
ADB="${ADB:-$(command -v adb || echo adb)}"
export MSYS2_ARG_CONV_EXCL="*"

# 若未设置 ANDROID_HOME，则尝试从 adb 所在路径推断（<sdk>/platform-tools/adb）
if [ -z "${ANDROID_HOME:-}" ]; then
  ADB_DIR="$(dirname "$ADB")"
  CANDIDATE="$(dirname "$ADB_DIR")"
  if [ -d "$CANDIDATE" ]; then
    export ANDROID_HOME="$CANDIDATE"
    export ANDROID_SDK_ROOT="$CANDIDATE"
  fi
fi

DEVICE="${1:-${ANDROID_SERIAL:-}}"
if [ -z "$DEVICE" ]; then
  DEVICES=$("$ADB" devices | awk 'NR>1 && $2=="device" {print $1}')
  COUNT=$(echo "$DEVICES" | grep -c . || true)
  if [ "$COUNT" -eq 1 ]; then
    DEVICE="$DEVICES"
  else
    echo "!! 未指定设备且无法自动确定唯一设备，请传序列号或设 ANDROID_SERIAL。"
    "$ADB" devices
    exit 1
  fi
fi
PKG="com.roundtable.oracle"
APK="build/app/outputs/flutter-apk/app-debug.apk"

echo "==> [1/4] 真机验收（$DEVICE）"
# --no-uninstall 让包留在手机上，避免卸载删数据；本脚本随后会重装正常包覆盖它。
"$FLUTTER" test integration_test/acceptance_test.dart -d "$DEVICE" --no-uninstall
TEST_RC=$?
if [ $TEST_RC -ne 0 ]; then
  echo "!! 验收未通过（rc=$TEST_RC）。仍会继续复原正常包，但请先看上面的失败项。"
fi

echo "==> [2/4] 重新构建正常包（入口 = lib/main.dart）"
"$FLUTTER" build apk --debug || { echo "!! 构建失败，手机上的 App 仍是白屏测试包，需手工处理"; exit 1; }

echo "==> [3/4] 校验 APK 入口"
if unzip -p "$APK" assets/flutter_assets/kernel_blob.bin 2>/dev/null \
     | strings 2>/dev/null | grep -q "integration_test/acceptance_test.dart"; then
  echo "!! APK 里仍是测试入口，拒绝安装。请先 flutter clean 再重试。"
  exit 1
fi
if ! unzip -p "$APK" assets/flutter_assets/kernel_blob.bin 2>/dev/null \
     | strings 2>/dev/null | grep -q "package:ai_roundtable/main.dart"; then
  echo "!! APK 里找不到 main.dart 入口，拒绝安装。请先 flutter clean 再重试。"
  exit 1
fi
echo "    OK：入口是 lib/main.dart"

echo "==> [4/4] 安装覆盖测试包"
"$ADB" install -r "$APK" || { echo "!! 安装失败（部分系统可能弹窗拦截，在手机上点允许后重试）"; exit 1; }
"$ADB" shell am force-stop "$PKG"
"$ADB" shell am start -n "$PKG/.MainActivity" >/dev/null
sleep 5

if "$ADB" shell "pidof $PKG" | grep -q .; then
  echo "    OK：App 已启动，进程存活。若界面仍异常请截图确认。"
else
  echo "!! App 启动后进程不存在，请抓 logcat 排查。"
  exit 1
fi

exit $TEST_RC
