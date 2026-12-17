# 圆桌神谕

一个只装在自己安卓手机上的「多 AI 议事厅」。丢一道题进去，4 个 AI 先各自**独立作答**（互相看不见），再**匿名互评**，最后不入群的**独立裁判**产出：

- 共识结论 + 置信度
- 未解决的分歧清单
- 未采纳的少数派意见
- 该自行核实什么

要解决的不是「多个 AI 一起答更快」，而是：**单模型答题时，你不知道它哪里可能错**。让它自己再检查一遍是无效的（同模型难否定自己）；换不同厂商、不同模型互相质证，吵出来的分歧点才是你该重点核实的地方。

> 本仓库是开源版：**不含任何真实 API Key、不含预置厂商/模型清单**。模型数量、API 地址、模型名全部由使用者自行决定（见下文「自定义模型与 API」）。

---

## 功能

| 功能 | 说明 |
|---|---|
| 讨论编排 | 独立作答 → 多轮匿名互评 → 裁判裁决（共识 / 分歧 / 少数派 / 置信度） |
| 双方案 | 「澜」轻澜（均衡速议，支持多模态输入）与「渊」重渊（纯文本深裁终审），可在新建页切换 |
| 知识库 | 可选附加一段「优先采信材料」，提示词里明确区分「来自材料」与「模型补充」 |
| 再辩一轮 | 裁判判「全体存疑」时可手动追加一轮（有上限，避免无界消耗），也可中途停止 |
| 流式展示 | 思考过程默认折叠，正文与思考分区显示，长答案自动折叠 |
| LaTeX 清洗 | 渲染前清理模型输出的 LaTeX 残留 |
| 本地持久化 | 历史讨论落盘（`conversations.json`），退出重进/杀进程不丢；可导出纯文本 |
| 密钥安全 | API Key 存 Android Keystore（`flutter_secure_storage`），不写进任何配置或导出文件 |
| 诊断页 | 连通性、流式、错误分类、多模型探测的自检入口 |

---

## 架构

```
新建讨论 ──▶ 编排层（DebateOrchestrator）
                │  Round 0：各席位并行「独立作答」（互相不可见）
                │  Round 1..N：并行「匿名互评」（他人答案匿名为 A/B/C…）
                │  收敛闸门：全体立场一致时提前收口
                ▼
              独立裁判（不入群）──▶ 共识 / 分歧 / 少数派 / 置信度
```

```
lib/
  core/            基础设施（不依赖业务）
    llm/           4 个协议适配器（openai / anthropic / gemini / custom）
    net/sse.dart   SSE 解析
    error/         错误分类（按 HTTP 状态码 + errorHandling 规则）
    ratelimit/     令牌桶限速 + 退避重试
    registry/      assets/models.json 解析
    secret/        Keystore 加密存储 + keyRef 约定
    text/          LaTeX 清洗
  domain/          业务逻辑（不依赖 Flutter UI）
    orchestrator/  提示词 + 并行编排 + 取消令牌 + 重试
    model/         DebateState / KnowledgeBase / ConvergentGate
    repo/          会话仓储 + JSON 落盘
  ui/
    pages/         列表 / 新建 / 辩论 / 设置 / 诊断 + 知识库表单状态机
    widgets/ theme/ 主题与通用组件
  app.dart         Provider 装配（改依赖先看这里）
assets/models.json 模型与方案注册表（使用者自行编辑）
test/              单元测试
integration_test/  真机验收测试（可选）
tool/              真机验收 + 自动复原脚本
```

---

## 快速开始

### 环境

- Flutter SDK（Dart `>=3.6.0 <4.0.0`）
- Android SDK（设置 `ANDROID_HOME`）
- 一台安卓机，或 Android 模拟器

### 构建与运行

```bash
flutter pub get
flutter analyze          # 期望 0 error / 0 warning
flutter test             # 离线用例全绿；联网用例在无密钥时自动跳过
flutter build apk --debug
flutter run              # 连上设备后安装运行
```

> 如 `flutter` 未进 PATH，请用完整路径（如 `C:/dev/flutter/bin/flutter`），并按需 `export ANDROID_HOME=...`。

### 运行联网测试（可选）

联网用例需要真实服务与真实密钥，且要求已把 `assets/models.json` 配成你自己的服务：

```bash
flutter test --dart-define=ROUNDTABLE_API_KEY=sk-xxx
# 或只跑端到端那一个文件：
flutter test test/gateway_e2e_test.dart --dart-define=ROUNDTABLE_API_KEY=sk-xxx
```

不带 `ROUNDTABLE_API_KEY` 时，联网用例自动跳过，不会失败。**不要**把真实密钥写进任何文件再提交。

### 真机验收（可选）

`flutter test integration_test/...` 会临时构建一份入口指向测试文件的 APK 并安装，直接手敲可能让手机上的 App 变白屏或丢数据。用脚本：

```bash
bash tool/acceptance_and_restore.sh [设备序列号]
```

脚本会：跑验收 → 重建正常包 → 校验入口 → 覆盖安装回手机。不传序列号时用 `ANDROID_SERIAL` 或 `adb` 自动选唯一在线设备；`FLUTTER`/`ADB` 环境变量可覆盖默认工具路径。

---

## 自定义模型与 API（重点）

**所有模型与 API 配置都在 `assets/models.json`，不需要改 Dart 代码。** 改完后重新构建/安装即可（`assets/` 是打包资源，不是热更新文件）。

> 真实 API Key **永远不写进这个文件**。文件里只写「密钥引用名」（`auth.keyRef`），真实密钥在 App 的「设置」页填写，加密存进 Android Keystore。

### 1. 三步改完

1. **设地址**：把 `gateway.baseUrl` 改成你的服务地址（如 `https://your-api-host/v1`）。单个模型也可以用自己的 `baseUrl` 覆盖。
2. **填模型**：在 `models[]` 里按需增删条目。**数量随便定**——可以 2 个辩手 + 1 个裁判，也可以 6 个辩手 + 2 个裁判。
3. **连方案**：在 `presets[].seats` / `judge` / `summarizer` 里填上面用到的 `key`。

然后打开 App → 设置 → 填入 API 密钥 → 保存并验证 → 新建讨论。

### 2. 文件结构

```jsonc
{
  "version": 3,
  "gateway": {
    "baseUrl": "https://api.example.com/v1",
    "kind": "openai-compatible"
  },
  "credentials": [
    { "keyRef": "default", "displayName": "默认密钥" }
  ],
  "globalDefaults": {
    "maxTokens": 4096,
    "timeoutSeconds": 180,
    "temperature": 0.6
  },
  "models":  [ /* 见下 */ ],
  "presets": [ /* 见下 */ ],
  "errorHandling": { /* 可选，见下 */ }
}
```

### 3. `models[]` 字段

| 字段 | 必填 | 说明 |
|---|---|---|
| `key` | 是 | 内部唯一 id（如 `my-model-a`）。数据库与 `presets` 引用它，**不要含空格/中文** |
| `displayName` | 否 | 界面显示名 |
| `vendor` | 否 | 厂商标记，仅展示/分组用，可留空 |
| `protocol` | 否 | `openai`（默认）\| `anthropic` \| `gemini` \| `custom` |
| `baseUrl` | 否 | 该模型自己的服务地址；不写则用 `gateway.baseUrl` |
| `modelName` | 是 | 发给服务端的真实模型名（如 `your-model-a`） |
| `auth` | 否 | `{ type, keyRef, headerName, paramName, prefix }`，见下 |
| `headers` | 否 | 额外请求头，如 `{ "X-Custom": "v" }` |
| `params` | 否 | 采样参数：`temperature`、`maxTokens`、`stream`、`reasoningEffort` 等；未写 `maxTokens`/`temperature` 时取 `globalDefaults` |
| `thinkingControl` | 否 | 思考控制，见下 |
| `capabilities` | 否 | `jsonMode`、`contextWindow`、`modalities`、`reasoningField` |
| `customSpec` | 否 | 仅 `protocol: "custom"` 时使用，见下 |
| `enabled` | 否 | 默认 `true`；`false` 时设置页与新建页不展示、不参与讨论 |

**`auth`（认证方式）**

| `type` | 行为 | 需要的字段 |
|---|---|---|
| `bearer`（默认） | 请求头 `Authorization: <prefix><key>` | `prefix` 默认 `"Bearer "` |
| `header` | 把 key 原样放进自定义请求头 | `headerName` |
| `query` | 把 key 拼到 URL 查询参数 | `paramName` |
| `none` | 不带密钥 | — |

`keyRef` 是密钥引用名，见「4. API 密钥怎么填」。

**`thinkingControl`（思考控制，可选）**

不同模型的思考控制差异很大，实测为准：

| `method` | 效果 | 相关字段 |
|---|---|---|
| `enable_thinking` | 发送 `enable_thinking: true/false` | `canDisable`（false 时始终传 true） |
| `reasoning_effort` | 发送 `reasoning_effort: <档位>` | `levels`（如 `["low","high","max"]`）；也可在 `params.reasoningEffort` 固定档位 |
| `thinking_budget` | 仅 Gemini：`thinkingConfig.thinkingBudget`（0=关闭） | — |
| `none` | 不发送任何思考参数 | — |

`verified` 只是给你自己做的标记（是否已实测过），不影响运行。

**`capabilities`**

- `jsonMode`：是否可用 JSON 模式（供裁判/结构化输出使用）
- `contextWindow`：上下文窗口（token），用于超长裁剪
- `modalities`：支持 `text` / `image` / `video` / `audio` 的子集；纯文本模型（只有 `text`）会被自动跳过带图题
- `reasoningField`：思考内容在响应体里的字段名，多数 OpenAI 兼容实现是 `reasoning_content`

**`customSpec`（仅 `protocol: "custom"`）**

用来接标准协议接不了的自建服务，全靠配置：

```jsonc
"customSpec": {
  "method": "POST",
  "bodyTemplate": "{\"model\":\"{{model}}\",\"messages\":[{\"role\":\"system\",\"content\":\"{{system}}\"},{\"role\":\"user\",\"content\":\"{{prompt}}\"}]}",
  "streamMode": "sse",                 // sse | ndjson | none
  "deltaPath": "choices.0.delta.content", // 正文增量的点号路径
  "doneMarker": "[DONE]",
  "errorPath": "error.message"
}
```

占位符：`{{system}}` / `{{prompt}}` / `{{history}}`（JSON 数组）/ `{{model}}`。`bodyTemplate` 必须是合法 JSON。

### 4. `presets[]` 字段

| 字段 | 说明 |
|---|---|
| `key` | 方案 id。**建议保持 `A-plus` / `C-heavy` 不要改**（历史会话按它关联；要改只改 `displayName`/`shortName`/`subtitle`） |
| `displayName` / `shortName` / `subtitle` | 展示名 / 徽章单字 / 副标题 |
| `seats` | 辩手模型 key 列表，**顺序即发言顺序** |
| `judge` | 裁判模型 key（不入群，只裁决） |
| `summarizer` | 摘要官模型 key（压缩上下文防超长） |
| `maxRounds` | 互评轮数（含第 0 轮独立作答之外） |
| `allowModalities` | 该方案允许的输入模态（如纯文本裁判方案只写 `["text"]`） |
| `blockReason` | 题目不被 `allowModalities` 支持时显示的禁用原因 |
| `extraRoundsLimit` | 「再辩一轮」最多追加次数（默认 2） |
| `isDefault` | 是否为默认方案 |

### 5. `errorHandling`（可选）

按响应体文本细分错误类型，让重试/提示更准。键名固定：`authInvalid` / `modelNotAllowed` / `thinkingNotSupported` / `badAudio` / `rateLimited` / `quotaExhausted` / `contextTooLong`；值为 `{ "http": 状态码, "match": 匹配子串 }`。留空则只按 HTTP 状态码分类。

```jsonc
"errorHandling": {
  "rateLimited": { "http": 429, "match": "rate limit" },
  "contextTooLong": { "http": 400, "match": "maximum context length" }
}
```

### 6. 增删模型的最小步骤

- **加一个辩手**：`models[]` 复制一条改 `key`/`modelName`/`baseUrl` → 把新 `key` 加进 `presets[].seats`。
- **换裁判**：改 `presets[].judge` 为另一个模型 `key`。
- **删模型**：删掉 `models[]` 里那条，并确保没有任何 `presets[]` 还引用它（`seats` / `judge` / `summarizer`）。
- **只想临时停用**：把该模型 `enabled` 设为 `false`，不用删配置。

### 7. API 密钥怎么填

- App → 设置 →「密钥」区，输入框粘贴密钥 →「保存并验证」。验证会真发一次极短请求；通过后加密写入 Android Keystore。
- **一个 `keyRef` 一把钥匙**：`models[]` 里 `auth.keyRef` 相同的模型共用一把密钥。示例模板全部用 `keyRef: "default"`，所以只需填一把。
- 若你的模型来自不同服务商、需要不同密钥：给它们配不同的 `keyRef`（如 `"vendorA"`、`"vendorB"`），设置页会自动按 `keyRef` 列出多个条目分别填写。
- 删除密钥：设置页对应条目点「删除」。删除后相关模型都无法调用，直到重新填写。
- 设置页顶部会显示每个 `keyRef` 被多少个模型共用，以及脱敏后的密钥尾号（`sk-ab...wxyz`）。
- 诊断页的临时密钥框**仅用于当次诊断，不落盘**。

---

## 测试

| 文件 | 覆盖 |
|---|---|
| `test/retry_and_usage_test.dart` | 用量上报、限速退避重试、仓储用量累加、文本导出 |
| `test/extra_round_test.dart` | 再辩一轮：追加轮次、上限、持久化、全体存疑文案 |
| `test/gateway_e2e_test.dart` | 注册表解析 + 联网端到端（需 `ROUNDTABLE_API_KEY`） |
| `test/regression_test.dart` | 回归用例（含可选联网用例） |
| `test/new_conversation_page_test.dart` | 新建页：方案切换、席位预览、模态拦截 |
| `test/debate_page_collapse_test.dart` | 辩论页折叠区展开/收起 |
| `test/persistence_test.dart` | 会话编解码与落盘 |
| `test/knowledge_test.dart` / `knowledge_form_test.dart` | 知识库提示词与表单状态机 |
| `test/math_clean_test.dart` | LaTeX 清洗 |
| `test/preset_naming_test.dart` | 方案 key（`A-plus`/`C-heavy`）与显示名 |
| `test/no_negative_insets_test.dart` | 源码护栏：禁止负 `EdgeInsets` |

> 测试里多处内嵌了 `models.json` 的最小样例；若你大改了字段结构，跑 `flutter test` 会第一时间报出来。

---

## 常见问题

**Q：改了 `assets/models.json` 不生效？**
A：`assets/` 属于打包资源，需要重新 `flutter run` / 重新构建安装。不是热更新。

**Q：为什么 `flutter analyze` 有 `package:flutter/material.dart` 弃用提示？**
A：较新 Flutter SDK 将整包标记弃用，提示迁移到 `package:material_ui/material_ui.dart`。这是既有工具链提示，不影响运行；升级 Flutter 时一并处理即可。

**Q：模型返回空内容？**
A：多半是 `maxTokens` 太小被思考吃光。建议 `maxTokens` 不低于 2048；或在诊断页用「探测全部模型」排查。

**Q：带图题的方案被禁用？**
A：该方案 `allowModalities` 不含 `image`（例如纯文本裁判）。在新建页切换到支持多模态的方案（如「澜」）。

**Q：停止按钮点了还显示「正在停止」？**
A：停止是协作式的：不再发新请求、结果丢弃；已在途的 HTTP 请求会自行结束。

---

## 已知限制

- **仅 Android**：密钥存储、前台服务等均按 Android 实现，未适配 iOS/桌面。
- **纯文本渲染**：正文以文本 + LaTeX 清洗展示，不解析 Markdown 富文本。
- **停止无法中断在途 HTTP**：见上。
- **回看历史只看最后一轮**：轮次切换 UI 尚未实现。
- **前台保活不完善**：锁屏后长任务仍可能被部分系统回收。
- **模板模型不可直接调用**：`assets/models.json` 中 `example-*` 均为占位示例，换成你自己的模型后才能跑通真实讨论（离线单测不受影响）。

---

## 安全与隐私

- 真实 API Key 只存在于 Android Keystore 与本机内存缓存；不写进 `models.json`、日志或导出文本。
- 讨论记录仅保存在本机应用私有目录（`conversations.json`），不上传任何服务器。
- 请勿把真实密钥提交进仓库、Issue 或截图。

---

## 许可证

MIT（见 `LICENSE`）。
