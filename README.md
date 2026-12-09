# 语境词本

在原句里记生词的 macOS 应用。遇到不认识的词，连同它所在的句子一起记下来，由 AI 判断它**在这句话里**是什么意思；同一个词遇到新意思时会自动加为新的义项。记下的词可以直接在应用里背：间隔重复、测验、拼写，都用你当初遇到它的那句话。

- **取词**：粘贴句子点词；网页划词按钮；在 PDF、电子书等任何软件里选中单词按快捷键，自动带上整句和书名
- **判断语境义的 AI 可切换**：claude.ai 账号、Codex（ChatGPT 账号）、本机 Ollama、任意 OpenAI / Anthropic 兼容的 API
- **背单词**：进度报告、间隔重复、四选一测验、句子挖空拼写、已掌握、易错词、学习记录
- **手机 / iPad**：Mac 当服务器，Safari 里打开，词表与 Mac 实时共用
- **导出**：CSV、Anki

![记生词：点一下不认识的词，AI 判断它在这句话里的意思](docs/screenshots/main.png)

<table>
<tr>
<td width="50%"><img src="docs/screenshots/review.png" alt="背单词进度报告"><br><sub>进度报告：已掌握 / 学习中 / 未学习，近 14 天的学习曲线</sub></td>
<td width="50%"><img src="docs/screenshots/study.png" alt="背诵"><br><sub>背诵：看原句回忆意思，按记忆程度打分</sub></td>
</tr>
<tr>
<td width="50%"><img src="docs/screenshots/quiz.png" alt="测验"><br><sub>测验：看句子选中文，或看中文选单词</sub></td>
<td width="50%" align="center"><img src="docs/screenshots/phone.png" alt="手机上的进度报告" width="260"><br><sub>iPhone / iPad 上用 Safari 打开，词表与 Mac 共用</sub></td>
</tr>
</table>

截图里是演示用的词表。

## 安装

需要 macOS 12 或更新版本，Apple 芯片和 Intel 芯片的 Mac 都可以。

### 下载安装（推荐，不需要 Xcode）

1. 到 [Releases](https://github.com/Edwardzayn/yujing-ciben/releases/latest) 下载 `YujingCiben-版本号-macOS-universal.zip`
2. 双击解压，把「语境词本」拖进「应用程序」文件夹
3. 打开它。第一次会提示「无法验证开发者」，这是因为应用没有经过苹果公证：到「系统设置 → 隐私与安全性」，在页面下方点「仍要打开」，再确认一次。之后就能正常打开

如果系统提示「已损坏，无法打开」，在终端里运行一次下面的命令再打开：

```bash
xattr -dr com.apple.quarantine /Applications/语境词本.app
```

更新时下载新版本，先退出正在运行的语境词本，再用新的替换「应用程序」里的旧版。词表不在应用里，不会因为替换丢失，「辅助功能」授权也会保留。

### 从源码构建

需要 Xcode 命令行工具（提供 `swiftc`，不需要完整的 Xcode）：

```bash
xcode-select --install
```

```bash
git clone https://github.com/Edwardzayn/yujing-ciben.git
```

```bash
cd yujing-ciben && ./build.sh
```

构建结果是同时支持 Apple 芯片和 Intel 的通用版，在 `build.noindex/语境词本.app`：

```bash
ditto build.noindex/语境词本.app /Applications/语境词本.app && open -a 语境词本
```

## 第一次设置

### 1. 选择判断语境义的 AI

点「AI 设置」，选一种服务，点「测试一下」确认能用：

| 服务 | 需要什么 | 说明 |
|---|---|---|
| claude.ai 账号 | 本机装好并登录 [Claude Code](https://claude.com/claude-code)（`claude` 命令） | 用你的 Claude 订阅，不需要 Key |
| Codex | 本机装好并登录 Codex 命令行（`codex`） | 用你的 ChatGPT 账号 |
| 本机 Ollama | 本机运行 [Ollama](https://ollama.com) 并下载一个模型 | 免费、离线，内容不上传 |
| API | 接口地址、模型名、API Key | 内置 OpenAI、DeepSeek、Kimi、通义千问、智谱、OpenRouter、Gemini、Claude 等预设，也可以自定义 |

API Key 只保存在本机「钥匙串」里。顶部的「取词 AI」下拉框可以随时切换。

### 2. 打开快捷键

点「快捷键」：

- **全局快捷键**（默认 ⌥⇧V）：在任何软件里按下，词本就会弹出来
- **取词快捷键**（默认 ⌥⇧C）：在 PDF 阅读器、Apple 图书、Zotero、预览、网页等任何软件里选中（双击）一个词，按下就带上整句自动记录，来源自动记为书名或文件名

取词要读取别的软件里选中的文字，需要在「系统设置 → 隐私与安全性 → 辅助功能」里打开「语境词本」（面板里有「去授权」按钮）。

### 3. 网页划词按钮（可选）

点「网页划词按钮」，把红色按钮拖到浏览器书签栏。在网页上选中生词，点一下这个书签即可记录。

## 使用

### 记生词

1. 在上方粘贴句子或整段文字
2. 点你不认识的词，立即记录，可以连续点；勾选「短语模式」可以多选几个词作为一个短语
3. 右侧显示这次的语境义，以及它是新义项还是你见过的意思

在输入框里双击单词也能记录。「来源」可以手动填，或从已有来源里选；用取词快捷键记录时会自动填上。

### 背单词

点「背单词」标签，先看到进度报告：已掌握 / 学习中 / 未学习、今日待学新词和待复习、完成度，以及近 14 天的学习曲线。

- **背诵**：看原句里标出的词，回忆意思，再按「忘了 / 模糊 / 记得 / 很熟」打分，按遗忘规律安排下次复习；Mac 上可用键盘（空格看答案，1–4 打分，5 已掌握，R 朗读）
- **测验**：看句子选中文，或看中文选单词；可以只测易错词
- **拼写**：句子里挖掉生词，看中文拼出来
- **已掌握，不再复习**：在卡片或词表里点，可随时恢复

上方的「来源」和「学习状态」筛选同样作用于背单词，可以只背某一本书里的词。

## 在 iPhone / iPad 上使用

Mac 当服务器，手机和平板用 Safari 打开，词表与 Mac 实时共用，查词用 Mac 上选好的 AI。

1. 在 Mac 上点「手机访问 → 打开手机访问」，面板里会出现二维码
2. 用手机相机扫码，在 Safari 里打开后点「分享 → 添加到主屏幕」

**同一个 Wi-Fi** 下扫「同一个 Wi-Fi」那个二维码即可。eduroam 这类校园、公共 Wi-Fi 通常禁止设备之间互连，这时：

- 在 Mac 和手机上都装 [Tailscale](https://tailscale.com)，登录同一个账号，扫面板里的「Tailscale」二维码；之后换任何网络（包括蜂窝数据）都能用
- 或者让 Mac 连手机的个人热点，再重新打开面板扫新的二维码

链接里带着配对码，只发给自己的设备；「换一个新链接」会让旧链接失效。Mac 需要开着、不睡眠，语境词本在运行。

### 手机上快速取词

在手机打开的词本里点「快速取词」，按里面的步骤设置：

- **Safari 网页**：添加「＋词本」书签。选中生词，点地址栏，再点书签，带上整句自动记录
- **其他 App**：用「快捷指令」建一个「记到语境词本」，选中整句后从「分享」菜单运行
- **Apple 图书**（分享菜单里没有快捷指令）：选中整句点「拷贝」，再运行快捷指令。iPhone 可以设成「轻点背面」，iPad 可以放进控制中心或用辅助触控

## 数据和隐私

- 词表和学习记录保存在本机 `~/Library/Application Support/语境词本/data.json`，可以用「导出 CSV」备份
- 取词和断句完全在本机完成，只有判断语境义时会把句子发给你选择的 AI 服务；选本机 Ollama 时什么都不上传
- API Key 保存在 macOS 钥匙串里，不会写进文件
- 手机访问只在你打开它之后才启用，需要配对码才能连接

## 项目结构

| 文件 | 内容 |
|---|---|
| `index.html` | 整个界面和逻辑（取词、记录、背单词、导入导出） |
| `app/main.swift` | macOS 外壳：窗口、存储、快捷键、辅助功能取词、调用 AI、手机访问服务器 |
| `app/make_icon.swift` | 生成应用图标 |
| `build.sh` | 编译、打包、签名 |
