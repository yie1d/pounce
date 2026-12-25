<p align="center">
  <img src="assets/AppIcon-1024.png" width="128" alt="Pounce">
</p>

<h1 align="center">Pounce</h1>

<p align="center">一个为中文用户做的原生 macOS 启动器：开 app、搜文件、粘贴常用账号、跑命令、剪贴板历史和划词翻译，都在一个 <code>⌘Space</code> 里。</p>

---

## 中文友好

很多启动器对中文只是「能显示」。Pounce 从一开始就按中文用户的习惯来做：

| 场景 | 怎么用 |
|---|---|
| 中文名的 app | `微信`、`weixin`、`wx` 都能找到微信 |
| 多音字 | 每种读音都收录，`重庆` 打 `cq` 也行 |
| 自己的条目 | 条目名、说明用中文写，也能用拼音首字母找 |
| 中文输入法 | 正在打拼音选字时不会触发搜索，选完才搜 |
| 中文路径 | 文件名、文件夹名是中文也能搜到 |
| 中文符号 | 计算器认 `×` `÷` `（）`，不用切英文 |
| 划词翻译 | 默认翻成简体中文，原文已经是中文就翻成英文 |
| 界面 | 菜单、设置、提示全是中文 |

拼音数据来自 [pinyin-data](https://github.com/mozillazg/pinyin-data)，覆盖 2.6 万多个汉字。文件名暂时只能打汉字搜，还不支持拼音。

## 特点

- **原生、轻**：Swift + AppKit，热点循环用 C 写，没有第三方依赖，不用 Electron 或 WebView。
- **文件搜索快**：自己建内存索引，FSEvents 增量更新。约 100 万个文件时，搜一次几毫秒；隐藏文件夹也能搜。
- **越用越顺手**：记住你在什么输入下选了什么，常用的排前面。
- **配置是纯文本**：`~/.config/pounce/` 下的 JSONC 文件，可以写注释，设置窗口改的也是同一份。

## 系统要求

- macOS 14 或更高
- Apple 芯片（arm64）
- 编译需要 Swift 6（装 Xcode 或 Command Line Tools 都可以）

## 安装

### 下载安装包

1. 从 Releases 下载 `Pounce.zip`，解压后把 `Pounce.app` 拖进「应用程序」。
2. 安装包没有经过苹果公证，第一次打开前，在终端里跑：

   ```bash
   xattr -dr com.apple.quarantine /Applications/Pounce.app
   ```

3. 让出 `⌘Space`：系统设置 → 键盘 → 键盘快捷键 → 聚焦，取消「显示聚焦搜索」，然后重新打开 Pounce。
4. 菜单栏 Pounce 图标 → 设置 → 通用 → 权限，按需打开：
   - **辅助功能**：粘贴、读取选中文字要用。
   - **完全磁盘访问**：搜桌面、文稿等受保护的文件夹要用，开完点「重启 Pounce」。
   - **自动化**：在终端里执行命令要用，点「请求权限」。

### 更新

装好以后不用再下载：菜单栏 Pounce 图标 → 检查更新…，或者 设置 → 关于 → 检查更新。Pounce 每天也会自己查一次（设置 → 关于 里能关），有新版本就弹出更新窗口。

更新窗口里点「安装更新」：显示下载进度 → 核对是作者的证书签的 → 显示「已下载好」，点「安装并重新打开」才替换 `/Applications/Pounce.app`。重开后会提示「已更新到 x」。权限不用重新给，也不用再跑 `xattr`。选「稍后提醒」的话，菜单里会显示「有新版本 x…」。0.3.0 以前的版本没有这个功能，要手动装一次。

设置 → 关于：看版本号、作者和源代码地址。

### 从源码编译

```bash
git clone https://github.com/yie1d/pounce.git
cd pounce
scripts/build.sh              # 编译、签名、装到 /Applications 并启动
scripts/build.sh --no-install # 只生成 build/Pounce.app
swift test                    # 跑测试
```

默认用临时签名。临时签名每次重新编译后，辅助功能权限要重新勾选。想免掉这一步，在「钥匙串访问」里建一个代码签名证书，把证书名写进 `scripts/.signing`（这个文件不进 git）。

## 用法

### 热键

| 热键 | 作用 |
|---|---|
| `⌘Space` | 主面板 |
| `⌘⇧V` | 剪贴板历史窗口 |
| `⌘⇧D` | 翻译选中的文字 |
| `⌘⇧F` | 打开翻译小窗 |
| `⌘⇧A` | 截图 |

### 主面板：开头打什么，就搜什么

| 开头 | 搜什么 | 例子 |
|---|---|---|
| 直接打 | app、内置命令、算式、网址和路径 | `wx`、`微信`、`3*1024`、`github.com/x` |
| `fd ` | 文件、文件夹、git 仓库 | `fd report .pdf` |
| `j ` | 自己的条目（账号、网址、目录、命令） | `j gh` |
| `s ` / `bd ` | Google / 百度 | `s swift` |
| `> ` | 在终端执行命令 | `> git status` |
| `port ` / `kill ` | 端口被谁占着 / 按名字找进程 | `port 3000` |
| `~/`、`/` | 列出文件夹里的东西 | `~/code/` |

### 搜文件（`fd`）

| 写法 | 意思 |
|---|---|
| `fd report` | 名字里带 report |
| `fd report .pdf` | 点开头是扩展名：只要 pdf |
| `fd report :img` | 冒号开头是类型组：`:dir` 文件夹、`:img` 图片、`:video`、`:audio`、`:doc`、`:code`、`:zip`，写在哪个位置都行 |
| `fd myapp/` | 只写文件夹：像访达一样列出它下面这一层；对上好几个同名文件夹时列出这几个 |
| `fd myapp/ .py` | 在叫 myapp 的文件夹里（往下所有层）搜 py |
| `fd myapp/src/main` | 固定路径：只在 `myapp/src` 这一层找名字带 main 的 |
| `fd ~/code/myapp/ .py` | 完整路径，只搜这一个文件夹 |

名字以 `.` 开头、或在 `.` 开头的文件夹里的，排在正常结果后面；打的词以 `.` 开头（`fd .env`）或范围是隐藏文件夹（`fd .tmp/ x`）时不往后排。

打 `:` 会列出全部类型组，打 `.` 会列出最近用过的扩展名，`Tab` 或 `↩` 补进去。直接打路径时也能用，比如 `~/code/ :dir`。

在 `fd` 里选中一个文件夹按 `Tab`，它会变成输入框左边的标签，后面的搜索都只在它里面；再按 `Tab` 往下钻，输入框为空时 `⌫` 退一层。标签里打 `>` 就在这个文件夹里开终端，`> 命令` 就在这里执行。

### 按键

| 按键 | 意思 |
|---|---|
| `↩` | 打开 / 粘贴 / 执行 |
| `⌘↩` | 在访达里显示 |
| `⌥↩` | 在终端打开 |
| `⌘C` | 复制路径或值 |
| `⌘↑` | 上一级 |
| `⌘Y` | 预览 |
| `⌘⌫` | 移到废纸篓 / 结束进程 |
| `⌘O` / 右键 | 操作列表（含「打开方式…」） |
| `Tab` | 补全 |
| `Esc` | 一层一层退出 |

### 条目（`j`）

条目文件是 `~/.config/pounce/entries.jsonc`，打 `j edit` 打开。字典是一层，字符串是值，可以一直嵌套：

```jsonc
{
  "url": {
    "_do": "open",
    "gh": "https://github.com",
  },
  "dir": {
    "_do": "open",
    "logs": "~/Library/Logs",
  },
  "cmd": {
    "build": { "_v": "npm run build", "_do": "run" },        // 在终端里执行
    "token": { "_v": "my-cli token --copy", "_do": "exec" }, // 后台执行，不开终端
  },
}
```

`_do` 可以是 `paste`（默认，粘贴到前台 app）、`open`、`copy`、`run`、`exec`。写在哪一层，下面都跟着用。只打每层名字的开头就能找到，比如 `j gh`、`j cmd b`。也可以在面板里打 `j add url/new https://...` 添加。

### 截图（`⌘⇧A`）

交互照 [Shottr](https://shottr.cc/)。按下热键时屏幕先冻住，再框选：

- 拖动框一块；单击选中鼠标下的窗口（没有窗口就整屏）。
- 有十字线和放大镜（`L` 开关）；方向键挪鼠标（`⇧` 一次 10 点）；拖的时候按住 `⇧` 是正方形。
- 空格切换到「选窗口」；`Esc` 或右键退出。

框完松手，图已经复制好，截图的地方浮出一张预览卡片，一直留到你关掉：

- 下面一排：编辑、复制、保存、识字、翻译、钉住；左上角 ✕ 关闭，顶上的点能拖动卡片。
- 双击图也是编辑；把图拖到别的 app 就是一个 PNG 文件；`Esc` 关掉。

点编辑进编辑窗口：

- 顶栏左边是复制、保存、钉图；中间是工具；右边是识字、翻译、撤销、重做。
- 裁剪：直接拖图的外圈（四条边、四个角），松手就裁，`⌘Z` 能撤回。
- 默认工具是「选择」：点中方框、箭头、文字可以拖动，`⌫` 删掉，双击文字重新编辑。
- 标注：方框、箭头、画笔、马赛克、文字。画完工具不变，接着画下一个；右上角出颜色和粗细。
- 画笔和马赛克是一笔一笔涂上去的（马赛克是涂抹，不是拉框），点不中也拖不动，`⌘Z` 撤掉最后一笔。方框、箭头、文字画完自动选中；用哪个工具都能点中它们的线拖动、改颜色。
- 单字母切工具：`V` 选择、`R` 方框、`A` 箭头、`D` 画笔、`B` 马赛克、`T` 文字。鼠标停在按钮上会显示名字和快捷键。
- 复制、保存、钉图以后窗口自动收起。
- 钉住的图一直在最上面，可拖动、滚轮或捏合缩放，右键调透明度；鼠标停上去点铅笔回到编辑窗口；双击或 `Esc` 关掉。

| 按键 | 作用 |
|---|---|
| `⌘C` / `↩` | 复制 |
| `⌘S` | 保存：弹出选位置的窗口，从默认文件夹开始（设置里选，默认 `~/Desktop`） |
| `⌘P` | 钉在屏幕上 |
| `⌘O` / `⌘⇧O` | 识字 / 识字并翻译 |
| `⌘Z` / `⌘⇧Z` | 撤销 / 重做（裁剪也能撤销） |
| `⌘+` / `⌘-` / `⌘0` | 放大 / 缩小 / 原始大小，也可以双指捏 |
| `Esc` | 取消选中或工具；都没有就收起窗口 |

第一次用要在 设置 → 通用 → 权限 打开「屏幕录制」，然后重启 Pounce。

### 其他

- **计算器**：直接打 `3*1024`、`0xff+1`、`50% of 380`、`sqrt(2)`，↩ 复制结果。
- **藏菜单栏图标**（只在 macOS 27 上有，默认关，设置 → 菜单栏）：把不常用的图标拖进「下沉框」，它们不在菜单栏上显示；点菜单栏上的三个点，下面弹出下沉框，点一个就临时放回菜单栏、打开它的菜单。按住 ⌘ 拖图标时三个点分成两个箭头，放到两个箭头中间就收起。下沉框里显示 app 图标。借用了系统内部接口（和 Thaw 一样），按 app 藏，只认「应用程序」里的 app。
- **Dock 锁定**（默认关，设置 → 小工具）：接外接显示器时把底部 Dock 锁在内置屏，鼠标碰到别的屏底边不会把它叫过去；可选「跑走了自动拉回」。
- **剪贴板**：记文字、链接、图片、文件，默认 500 条。主面板开着时按 `⌘⇧V`，选中的内容会填进主面板的输入框。
- **翻译**：兼容 OpenAI 接口的服务都能用（DeepSeek、OpenAI、Kimi、通义、智谱、Ollama 或自定义）。API Key 存在钥匙串里。
- **设置**：菜单栏图标 → 设置。每个功能都能单独关掉。

## 数据放在哪

| 内容 | 位置 |
|---|---|
| 配置、条目 | `~/.config/pounce/` |
| 文件索引、剪贴板、使用记录 | `~/Library/Application Support/com.yie1d.pounce/` |
| 翻译 API Key | 登录钥匙串 |

所有数据都只在本机。Pounce 只在这几种情况下联网：翻译时把文字发给你配置的翻译服务；设置里显示网页搜索引擎时，去取那个网站的图标；检查更新时访问 GitHub。

注意：条目文件是明文，别放进 git 或网盘同步。

## 致谢

开发中参考了这些项目，在此感谢：

- [Alfred](https://www.alfredapp.com/)
- [Raycast](https://www.raycast.com/)
- [Everything](https://www.voidtools.com/)
- [Cling](https://lowtechguys.com/cling/)
- [CVAssistant](https://github.com/826541814/CVAssistant)
- [oil-find](https://github.com/oil-oil/oil-find)
- [sift](https://github.com/kylianmarceau/sift)
- [pinyin-data](https://github.com/mozillazg/pinyin-data)
- [fzf](https://github.com/junegunn/fzf)
- [nucleo](https://github.com/helix-editor/nucleo)
- [fd](https://github.com/sharkdp/fd)
- [Asyar](https://github.com/Xoshbin/asyar)
- [litecast](https://github.com/kumayu0108/litecast)
- [Sol](https://github.com/ospfranco/sol)
- [Vicinae](https://github.com/vicinaehq/vicinae)
- [Loungy](https://github.com/MatthiasGrandl/Loungy)
- [tauri-nspanel](https://github.com/ahkohd/tauri-nspanel)
- [Maccy](https://github.com/p0deje/Maccy)
- [capcap](https://github.com/realskyrin/capcap)
- [Capso](https://github.com/lzhgus/Capso)
- [TRex](https://github.com/amebalabs/TRex)
- [Flameshot](https://github.com/flameshot-org/flameshot)
- [Shottr](https://shottr.cc/)
- [Snipaste](https://www.snipaste.com/)

第三方许可证见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

## 许可证

[MIT](LICENSE)
