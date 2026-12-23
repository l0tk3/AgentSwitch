# agents-v0：Agents——四个 agent CLI 的安装、更新与版本

2026-10-06 用户：我觉的 agent switch 应该自带一个 cli 管理功能，自动提示 Claude code、codex、opencode、pi 是否安装、点击安装功能、更新探测功能、一键更新功能、安装测试版功能、选中某个版本和删除某个版本的功能；测试版和正式版分开存放，分开更新，安装的正式版可以在命令行直接调用，然后在 agentswitch 设置里可以选择选中哪个版本使用，删除哪个版本（app 里的 codex 不可删除）（删除应该有警告）；然后做好缓存管理，不要留下一直堆积的垃圾。

随后定的两件事：已有的安装“AgentSwitch 管理，但是要求卸载了 AgentSwitch 也不影响原有的使用”；测试版“另起名字放到命令行”。

**2026-11-11：Grok 不在这一页里。** 终端能开 Grok 了（terminal-v0 §3 “Grok”），但它的安装、更新和选版本还没有做：它照 xAI 的说明自己装、自己更新（`grok update`），服务自己找它——`GROK_BIN`，其次 PATH，其次 `~/.local/bin/grok`、`~/.grok/bin/grok`。新建面板里它没装时同样写 `Not Installed`。

**2026-11-26：Antigravity CLI 也不在这一页里。** 终端能开它了（terminal-v0 §3 “Antigravity”），安装、更新和选版本没有做：服务自己找它——`AGY_BIN`，其次 PATH，其次 `~/.local/bin/agy`。它每次启动都会起一个后台更新，AgentSwitch 的终端里关掉了（`AGY_CLI_DISABLE_AUTO_UPDATE=true`）。

本文是草案；界面以演示页 `docs/design/concepts/agents.html` 为准。此前 app-v0 §4 的规定是“执行器需自行安装并登录，应用只检查、不代为运行安装命令”，本文取代其中“只检查”的部分；登录仍由用户自己在终端里完成。

## 0. 要点

- **正式版装在各家自己的地方**。AgentSwitch 替你安装、探测更新、更新、换版本、卸载，但装出来的东西和你自己照官方说明装的一模一样：同样的位置、同样的目录结构、同样的命令名，各家自带的更新照常工作。命令行和 CLI 之间不夹任何 AgentSwitch 的东西。**删掉 AgentSwitch 后，它们就是一套普通的官方安装**，照常能用、照常自己更新。
- **测试版和指定版本放在 AgentSwitch 自己的版本库里**，和正式版分开存放、分开更新。测试版在命令行里另起名字：`claude-beta`、`codex-beta`、`opencode-beta`（pi 没有测试通道）。版本库不在应用包里，也不在应用的数据目录里；它的启动脚本不依赖应用，删掉 AgentSwitch 后仍然能用，也可以整个删掉而不影响正式版。
- **AgentSwitch 自己用哪一个，在设置里选**：每个 agent 一项——正式版、测试版、某个指定版本，Codex 另有 ChatGPT App 自带的那份。命令行里用哪个和 AgentSwitch 用哪个互不相干。
- **只动程序文件**。登录、配置、会话记录、插件一概不碰；删除只在几处已知的程序目录里进行，每次删除先说清楚删什么、多大。
- **下载的东西先校验再使用**：只从各家的官方地址下载，按官方公布的校验值（SHA-256 / SHA-512）核对，不符就丢弃。
- **不留垃圾**：下载放在临时目录、用完即删、启动时清扫；测试版每个 agent 只留一个版本，更新即替换；指定版本只有你明确装的那些；各家自己攒下的旧版本可以一键清掉。

## 1. 四家怎么发布、怎么安装（2026-10-06 实测）

| | 正式版 | 测试版 | 官方安装位置 | 它自己的更新 | 校验 |
|---|---|---|---|---|---|
| Claude Code | `downloads.claude.ai/claude-code-releases/stable`（当日 2.1.285） | 同处的 `latest`（2.1.291） | `~/.local/share/claude/versions/<版本>`（单个可执行文件，约 230 MB），`~/.local/bin/claude` 是指向当前版本的链接 | 后台自动更新；`claude update`；`claude install <stable\|latest\|版本>` | `/<版本>/manifest.json` 里各平台的 SHA-256 与大小 |
| Codex | `releases.openai.com/codex/channels/latest`（0.160.1），与 GitHub `openai/codex` 的正式发布一致 | GitHub 上的预发布（`rust-v0.162.0-alpha.16`，一天数个） | 官方脚本装到 `~/.codex/packages/standalone/`，`~/.local/bin/codex` 链接过去；另一种是 ChatGPT App 自带的一份 | `codex update`（自己认得安装方式） | 发布文件各带 `sha256:` 摘要，另有 `codex-package_SHA256SUMS` |
| OpenCode | v2：npm `@opencode/cli-<平台>` 的 `latest`（2.0.24），`opencode.ai/update/api/latest/cli/npm` 给出当前版本 | 同一个包的 `beta`（`0.0.0-beta-19507`）、`dev` | `~/.opencode/bin/opencode`（单个可执行文件），旁边一个三行的 `opencode2`（启动同一个程序） | `opencode upgrade [版本] [--method curl]` | npm 的 `dist.integrity`（SHA-512） |
| pi | npm `@earendil-works/pi-coding-agent` 的 `latest`（1.0.4），`pi.dev/api/latest-version` | 没有 | `~/.pi/agent/install/releases/<版本>/`（一组 npm 包，需要 Node.js ≥ 22.19），`current-version` 记当前版本，启动脚本是 `~/.pi/agent/bin/pi`；**命令放在哪由它的安装脚本看 PATH 决定**（见下） | `pi update self` | 发布清单里每个包的 `integrity` |

几件要紧的事：

- **OpenCode 只认 v2 这条线**。GitHub 上标为最新的是 v1（1.18.x），而 AgentSwitch 的 OpenCode 集成按 v2 写（`session_v2`、`serve` 的接口、`session delete`）。找到的 v1 只列出来、标明不支持，不提供安装和更新。
- **Claude Code 的两个通道**：`latest` 是它默认跟的通道，`stable` 大约晚一周、跳过出过问题的版本。它没有公开的预发布，这里把 `stable` 当正式版、`latest` 当测试版。原位安装跟哪个通道是 Claude Code 自己的设置（`autoUpdatesChannel`），AgentSwitch 显示它、不替你改；所以原位安装的版本可能比 `stable` 新，这时不算“有更新”。
- **各家自带的更新**：原位安装的照常工作（这正是“不影响原有的使用”）。版本库里的副本由 AgentSwitch 启动或经 `*-beta` 启动时关掉它们的自更新（Claude Code `DISABLE_AUTOUPDATER=1`，OpenCode `OPENCODE_DISABLE_AUTOUPDATE=1`），否则一个测试版会在后台把原位的正式版换掉。
- **pi 的命令不在固定位置**。它的安装脚本在 PATH 里找第一个可写的 `~/.local/bin`、`~/bin`、`~/.bin`、`~/local/bin`，没有就用 Homebrew 的 bin（`/opt/homebrew/bin`），在那里放一个指向 `~/.pi/agent/bin/pi` 的链接；都没有时命令就是 `~/.pi/agent/bin/pi` 本身。放在哪记在 `~/.pi/agent/install/managed-install.json` 的 `entrypoint.path` 里。所以认 pi 的原位安装看的是启动脚本和这个记号，不是某个固定的命令路径；记号指向的东西不是那个启动脚本时不信它。其余三家的命令位置是固定的。
- **各家安装脚本对 PATH 的做法不同**（命令所在的目录不在 PATH 里时）：Codex 的脚本往 shell 配置里加一段带记号的 `export PATH=…`（当日实测写进了 `.zprofile`）；OpenCode 的脚本往已有的 `.zshrc` 等文件里加一行（有 `--no-modify-path`）；Claude Code 只打印一句提示；pi 没有终端时不改。
- **OpenCode 的更新要指明安装方式**：`~/.opencode/bin` 不在 PATH 里时 `opencode upgrade <版本>` 认不出自己是怎么装的（“Could not detect the installation method”），加 `--method curl` 就是官方脚本那一种。
- **本机当日的样子**：Claude Code 原生安装 2.1.291，自己攒了 3 个版本共 660 MB；Codex 只有 ChatGPT App 里那份（当晚随 App 从 0.158.0-alpha.2.1 变成 0.160.1）；OpenCode 2.0.18；pi 0.87.1（落后一个大版本）。

## 2. 三种来源

每个 agent 在设置里是一张表，每行一个“安装”：

| 来源 | 在哪 | 命令行 | 谁更新 | 能删吗 |
|---|---|---|---|---|
| **Stable**（原位安装） | 各家的官方位置（§1） | `claude` `codex` `opencode` `pi` | 它自己，或你在这里点 Update | 能（卸载；先警告） |
| **Beta** | 版本库 `beta/` | `claude-beta` `codex-beta` `opencode-beta` | 只在这里点 Update | 能 |
| **Pinned**（指定版本） | 版本库 `pinned/<版本>/` | 没有 | 不更新（它就是那个版本） | 能 |
| **ChatGPT App**（仅 Codex） | `ChatGPT.app` 里 | 没有 | 随 App | 不能 |
| **Other**（别处找到的，如 Homebrew、npm 装的，或 OpenCode v1） | 原处 | 原样 | 它自己的安装方式 | 不在这里删；写出它在哪、怎么卸 |

- 版本库在 `~/.local/share/agentswitch/cli/`（不带空格的路径；不随应用的数据目录走）：`<agent>/beta/<版本>/`、`<agent>/pinned/<版本>/`、`downloads/`（进行中的下载）。
- 版本库里每个版本的文件夹里有一个启动脚本 `launch`：几行 shell，设好关掉自更新的变量，`exec` 这个版本的程序。AgentSwitch 选用版本库里的版本时运行的就是它。`*-beta` 是 `~/.local/bin/` 里指向当前测试版 `launch` 的符号链接；AgentSwitch 只改写、只删除指向版本库的链接，同名的东西不是它放的就不动，并在界面上写 `Not on the Command Line`。`~/.local/bin` 不在登录 shell 的 PATH 里时，界面写出要加的那一行，AgentSwitch 自己不改 shell 配置。
- Pinned 是“给 AgentSwitch 用的某个确定版本”：某个新版本出问题时退回去用，或固定在验证过的版本上。它不上命令行。pi 的程序是一组 npm 包，暂不做 Beta 与 Pinned（它也没有测试通道）；要换版本就把原位安装换成那个版本（官方脚本的 `?version=`）。

## 3. AgentSwitch 用哪一个

- 每个 agent 选一行（单选）。默认：有 Stable 用 Stable；Codex 没有 Stable 时用 ChatGPT App 那份；都没有就是没装。
- 选择记在应用的设置里；应用启动服务时把四个路径交给它（`CLAUDE_BIN`、`CODEX_BIN`、`OPENCODE_BIN`、`PI_BIN`，后两个是新加的；Codex 原来写死在模型目录文件里，现在环境变量优先）。**改选择要重启服务才生效**：界面上写“重启服务后生效”，有任务在跑时先问；已经开着的终端继续用它启动时的那个程序。
- 选了版本库里的版本时，交给服务的是那个版本的启动脚本（同 `*-beta`，关掉自更新），所以服务不需要知道这些变量。
- 选中的那一行被删掉、或它的程序不见了：退回默认，并在这一页和环境检查里标出来。
- **低于验证过的版本时提醒**：每个 agent 记一个 AgentSwitch 验证过的最低版本（Codex 0.158、OpenCode 2.0.18、Claude Code 2.1.280、pi 0.87）。选更旧的不拦，只在那一行写“低于 AgentSwitch 验证过的版本”。

## 4. 更新探测

- 应用问各家的发布地址（§1 表里的那些）：应用启动时、打开这一页时、点 `Check Now` 时，以及应用运行期间上次的结果满 12 小时时（每小时看一眼，结果还新就谁也不问）。某一家上次没答复的，满 1 小时就再问。结果连同时间记在应用的数据目录里，下次打开先显示上次的结果。
- 一行“有更新”的条件：它跟的通道有比它新的版本。Stable 行按正式版比（Claude Code 的原位安装按它自己跟的通道比）；Beta 行按测试版比；Pinned 和 ChatGPT App 不比。
- 有更新时：这一页的那一行出 `Update → 版本`；设置侧栏的 `Agents` 带数字；环境检查清单多一行 `Agents  2 Updates  [ Show ]`（不算未完成：更新与否由你定）。**不自动安装**，只提示。
- 探测只读发布信息，不带任何本机信息；GitHub 的匿名接口每小时 60 次，12 小时一次绰绰有余，失败就保留上次的结果并标出时间。

## 5. 操作

每个操作是一个任务：有进度（下载的字节数）、有日志、能取消（下载阶段；各家的安装程序一旦开始运行就让它跑完）、同一个 agent 同时只做一个。失败不留半成品。

| 操作 | Claude Code | Codex | OpenCode | pi |
|---|---|---|---|---|
| 装 Stable | 下载 `stable` 那个版本的程序、校验摘要与签名，然后运行它的 `install stable`（官方脚本就是这么做的） | 运行官方安装脚本（`CODEX_NON_INTERACTIVE=1`） | 运行官方 v2 安装脚本，`--version <版本>` | 运行官方安装脚本（需要 Node.js ≥ 22.19，没有就说明并停下，不替你装 Node；脚本没有终端时本来也不装） |
| 更新 Stable | `claude update` | `codex update` | `opencode upgrade <版本> --method curl` | `pi update self` |
| 装 / 更新 Beta | 下载 `latest` 的程序、校验，放进版本库 | 下载最新预发布的 `codex-package`、校验、解包进版本库 | 下载 `beta` 的 npm 包、校验、取出程序 | — |
| 装 Pinned | 同上，指定版本 | 同上，指定版本（正式或预发布） | 同上，指定版本（v2） | — |
| 删 Stable（卸载） | 删 `~/.local/share/claude/` 与 `~/.local/bin/claude` | 删 `~/.codex/packages/standalone/` 与 `~/.local/bin/codex`、`codex-code-mode-host` | 删 `~/.opencode/bin/opencode` 和脚本放的那个 `opencode2`；`bin/`、`~/.opencode/` 空了就一并删 | 同它自己安装脚本的卸载：删命令的链接（在哪看它的记号）、`~/.pi/agent/bin/pi`、`~/.pi/agent/install/`；`bin/` 里它的工具下载的 `fd`、`rg` 留着 |
| 清旧版本 | 删 `versions/` 里不是当前的那些 | — | — | 删 `releases/` 里不是当前的那些 |

- 官方脚本从各家的地址取到临时目录再运行，日志里记下地址和脚本的 SHA-256；运行时不带 `sudo`，不在终端里弹问题（各家的非交互开关）。取到的东西不是脚本（比如一页拦截页）就不运行。
- **安装程序拿到的是你的终端里的 PATH**（登录 shell 自己报的那个，不是应用给服务补过目录的那个），其余只有 `HOME`、`USER`、`SHELL`、`LANG` 这几样：所以它做的事和你在终端里亲手运行它完全一样，包括 §1 说的——命令所在的目录不在 PATH 里时，Codex 与 OpenCode 的脚本会往你的 shell 配置里加它那一行。这是“装出来和自己装的一模一样”和“装完在命令行里直接能用”的一部分；AgentSwitch 自己不写 shell 配置。装完后重新问一次登录 shell 的 PATH；仍有命令所在的目录不在 PATH 里的（Claude Code 和 pi 不改配置），页面底部写出要加的那一行。
- 每个 agent 一份操作日志 `~/Library/Logs/AgentSwitch/agent-<agent>.log`，下一次操作覆盖它：取了什么地址、脚本的摘要、运行了什么命令（环境变量只记名字）、输出的末尾 80 行（去掉颜色和转圈）、怎么结束的。
- 装完、更新完都跑一次 `--version` 确认，再重新扫描这一页。更新 Beta 时新版本确认能跑之后才删旧的。
- **删除先警告**：对话框写明删的是哪个版本、哪些路径、多大，以及“登录、配置和会话记录不受影响”；删 Stable 另写“命令行里的 `claude` 将不可用”；正被 AgentSwitch 选用的那一行写“删除后改用 …”。那个程序正在运行时不让删，写明请先关闭使用它的终端或任务。ChatGPT App 那一行没有删除。
- **“正在运行”怎么认**：看每个进程的程序的真实路径（内核记的那个，链接已解开——从 `~/.local/bin/claude` 启动的进程，程序是 `~/.local/share/claude/versions/2.1.291`），再看命令行（pi 是 `node` 运行的脚本，路径在参数里）。按整段路径比，`2.1.28` 不是 `2.1.288`。
- 删之前再看一次：那个命令还是当初问的那个安装（期间变成了别的东西就不动，说“安装已有变化”）。
- 删除只认这几处：版本库之内；§1 表里各家的程序目录；`~/.local/bin` 里指向这些目录的链接和带记号的 `*-beta` 脚本。路径先解析成真实路径再比对，目录本身是符号链接的不删。`~/.claude`、`~/.codex` 的其余部分、`~/.pi/agent` 的其余部分、`~/.local/share/opencode` 永远不碰。

## 6. 不留垃圾

- `downloads/`：每个任务一个文件夹，成功、失败、取消都删掉；应用启动时把里面剩下的全部删掉。
- 版本库里空了的文件夹不留：没有测试版、没有指定版本、没有进行中的下载时，磁盘上就没有版本库（`rmdir`，里面刚放进东西的不会被删）。
- Beta 每个 agent 只有一个版本。Pinned 只有你装的那些，每行写出大小。页面底部写版本库的总大小。
- 各家自己攒下的旧版本（Claude Code 的 `versions/`、pi 的 `releases/`）在 Stable 行下面单列一行：几个、多大、`Clean Up…`。
- 官方脚本的临时副本用完即删；每个 agent 的操作日志只留最近一次。
- 探测结果是一个小文件，覆盖写。

## 7. 安全

- **来源固定**：只连 §1 表里的主机（`downloads.claude.ai`、`releases.openai.com`、`api.github.com` 与 GitHub 的发布文件、`registry.npmjs.org`、`opencode.ai`、`pi.dev`、`chatgpt.com`），全部 HTTPS；重定向只允许落在各家的发布主机上。
- **先校验后使用**：放进版本库的每个文件先按官方校验值核对；清单里的版本号、平台名、文件名按固定格式检查后才拼进地址和路径；解包拒绝带 `..` 和绝对路径的条目。
- **安装和删除只在这台 Mac 上点**：这些操作不经服务，手机和网页上没有入口（手机上以后只显示“有更新”）。
- **不提权**：不用 `sudo`，不装系统级的东西。
- **凭据不相干**：这一页不读任何登录文件；“是否登录”仍是环境检查里原来那套只看存在与否的检查。
- 版本库和各家的安装一样是用户自己的文件；执行器能不能改它，和它能不能改 `~/.local/bin/claude` 是同一个问题，不在本文解决。

## 8. 界面

> 2026-12-23 起页面的样子由 §14 取代：这里的每一项操作都还在，换了位置。

设置窗口侧栏新的一页 `Agents`（在 `Environment` 上面）。系统表单保持原生，短词按 ui-v0 §7.2.7，说明是正式中文。

- 顶上一行：上次检查的时间、`Check Now`；有更新时 `N Updates`。
- 每个 agent 一组：标题是它的标记和名字；下面每行一个安装——单选标记（AgentSwitch 用哪个）、来源（`Stable` `Beta` `Pinned` `ChatGPT App` `Other`）、版本、命令名或位置、大小，右边是这一行的按钮（`Update → 2.1.292`、`Delete…`）。没装的来源是一行淡色的 `Not Installed` 加 `Install`。组尾 `Install Version…`。
- 进行中的操作占住那一行：进度条和它在做什么（`Downloading 112 / 233 MB`、`Verifying`、`Unpacking`、`Checking`、`Installing`、`Updating`、`Removing`），`Cancel`（过了下载阶段是灰的）。失败时那一行写原因，`Show Log` 打开这个 agent 的操作日志，`OK` 收起；失败只占住它自己那一行，这个 agent 的其他按钮照常可用。
- 环境检查清单和首次运行向导里没装的那几项（Claude Code、Codex、OpenCode），原来是一行安装命令加 `Copy Command`，现在是 `Install`：点了跳到这一页并开始装它的 Stable（通道还没读到时安装自己先问）。安装期间那一行写 `Installing`、不算未完成；没装成时那一行下面写原因，仍可再点。装好后环境检查自动重测，那一行变成 `Signed Out` 和 `Sign In`——登录仍在终端里由你完成。
- 改了选用的版本：页面顶上出一条“重启服务后生效”和 `Restart Service…`；**那个 agent 自己的组里也写一行** `Applies After Restart`，说明服务现在还在用哪个、重启后改用哪个，旁边同一个按钮（2026-10-06：只有顶上那条时，在下面的组里选了版本的人看不到它，以为没生效）。
- 页面底部：版本库的位置与总大小；命令（各家的和 `*-beta`）所在的目录不在登录 shell 的 PATH 里时，每个目录一句：哪些命令还不能直接用、要加的那一行。登录 shell 问不到时不写。

## 9. 落在哪里、分几步

**在 Mac 应用里做，不在服务里做**：下载要走系统的网络设置，安装和删除只该在这台 Mac 上点，选择在启动服务时生效——这几件都是应用已经在做的事（环境检查、把 `claude` 和 `opencode` 的路径交给服务）。服务只多认两个环境变量。Linux 纯服务端主机（mesh-v0）没有这一页，照旧自己装。

- `AgentSwitchMacCore/Agents/`：四家的发布信息怎么取、怎么读（纯函数，带测试）；扫描本机的安装；版本库与启动脚本；每个操作的步骤；删除的路径检查。
- `AgentSwitchMac/AgentSettings/`：这一页（2026-12-23 前是 `AgentsView.swift`）。
- 服务：`CODEX_BIN`、`PI_BIN`。

1. **看得见**：扫描四个 agent 的所有安装（含 pi 与 ChatGPT App 的 Codex）、探测更新、这一页列出来、选 AgentSwitch 用哪个。不装不删。**已做**（2026-10-06）：`AgentSwitchMacCore/Agents/`（`AgentCLI` 与版本比较、`AgentInventory` 扫描、`AgentReleases` 发布信息与 `AgentUpdates`、`AgentSelection`、`AgentText` 与行的顺序；`AgentsTests`，`AGENTSWITCH_AGENTS_LIVE=1 swift test --filter AgentsTests/testLive` 扫描本机并真去问四家），`AgentsView`，服务认 `CODEX_BIN` 与 `PI_BIN`（`tests/agentBinaries.test.ts`）。这一步里有更新的行只写 `版本 Available`、没装的行只写通道的最新版本，按钮随后两步加上。`-designPreview <目录> -designPreviewOnly agents` 出这一页的三种状态。
2. **Beta 与 Pinned**：版本库、下载校验、`*-beta`、删除。**已做**（2026-10-06）：`AgentArtifacts`（一个版本是哪个文件、该是什么摘要）、`AgentTransfer`（下载，重定向只跟到名单上的主机）、`AgentStore`（下载 → 核对大小与摘要 → 解包（拒绝出界的条目和链接）→ 核对签名的开发者团队与 `--version` → 写启动脚本、整个文件夹挪到位 → `*-beta` 改指、旧测试版删掉；删除；启动时清扫）、`AgentJob`（行上的进度、可否取消）。`AgentStoreTests` 用假的发布方走完全部路径；`AGENTSWITCH_AGENTS_LIVE=store swift test --filter AgentStoreTests/testLiveStore` 在临时目录里真下载三家的测试版（当日 754 MB，全部通过摘要、签名、版本三道检查并能运行）。
3. **Stable 的安装、更新、卸载与清旧版本**。**已做**（2026-10-06）：`AgentNative`（运行各家自己的安装程序与更新命令；卸载与清旧版本只删 §5 表里的那几处）、`AgentLog`、页面上的 `Install` `Update →` `Delete…` `Clean Up…` `Show Log` 与三个确认对话框。`AgentNativeTests` 用几行 shell 充当各家的安装程序，放的文件与实测的布局一致；`AGENTSWITCH_AGENTS_LIVE=native swift test --filter AgentNativeTests/testLiveNative` 在临时目录里用四家真的安装程序走一遍 安装 → 它自己的更新 → 卸载（当日全部通过；装齐 936 MB，卸载后剩 33 MB，是各家自己的配置与缓存）。这一遍测出了 §1 里新写的三件事（pi 的命令位置、OpenCode 的 `--method curl`、各家对 PATH 的做法）。
4. 环境检查清单、首次运行向导接上 `Install`；手机设置里显示“有更新”。**Mac 这一半已做**（2026-10-06）：`SetupAction.installAgent` / `.showAgents`、清单的 `Installing` 与失败原因、`Agents  N Updates` 一行、启动时与满 12 小时的自动探测（`AgentReleaseInfo.isDue`）。**手机上显示“有更新”没做**：要先让服务知道这台 Mac 上装了什么、各家出了什么（现在只有应用知道），是另一件跨服务与 iPhone 的事。

## 10. 没定的

- Claude Code 的原位安装要不要在这里切通道（改它自己的 `autoUpdatesChannel`）。现在只显示。注意它自己的 `install stable` 会把这个设置写成 `stable`：在这里装的 Stable 跟 `stable` 通道。
- 卸载后各家留下的缓存（`~/.npm`、`~/.cache` 里它们的东西）不清：那和手动卸载一样，也不是越积越多的东西。
- pi 的 Pinned：要在版本库里装一组 npm 包，等它的发布方式稳定再说。
- 版本库里的程序要不要对执行器只读（同受保护路径一类的事）。

- **换版本不重启服务**（2026-10-13，用户：能不能切换agent版本和配置的时候不重启服务呢？；草案，未做）。先说清现状：**切换配置本来就不重启**——配置是开终端时选的（profiles-v0 §3.3），新建、改代理、改 key 都只影响之后新开的终端。要重启的只有“改选用的版本”，因为四个程序的路径是应用启动服务时用环境变量给的（§3），服务只在启动时读一次。提议改成服务运行中也能收：
  - 应用改了选择就告诉服务（本机口，一个新接口，只在 Mac 上），服务换掉自己记的路径；**新开的终端立即用新版本**，开着的终端不动（它们本来就各用启动时那一个）。这一半很小：启动器现在拿的是一张固定的表，改成每次开终端时现查。
  - 调度那边不止是换一个路径：Codex 的执行器、OpenCode 的常驻 serve、用量与模型探测都各攥着一个已经起好的进程。提议它们在**下一个任务开始、且自己手里没有任务在跑时**换成新程序；正在跑的任务用旧的跑完。
  - 界面上“重启服务后生效”那两处就不需要了，改成一行 `In Use From the Next Terminal`；调度还没换过来时写明还在用哪个。
  - 要定的：调度那一半要不要一起做（只做终端那一半的话，调度仍要等下一次重启，界面得把两者分开说）。

## 11. 代理：四家认不认（2026-10-07 实测）

2026-10-07 用户：接下来要构思一下账号切换相关的问题，首先这几个agent吃代理吗。这里只记测到的事实，账号切换本身还没有设计。

**怎么测的**：`packages/daemon/scripts/agent_proxy_check.py`（不是测试）。每个 agent 用假密钥和一次性的配置目录各跑一次，代理变量指向本机一个只记下“被要求连哪里”、一律拒绝的监听端口；没有请求到达任何服务商，没有用到任何账户。

| agent | 设了 `HTTPS_PROXY` / `HTTP_PROXY` | 只设 `ALL_PROXY=socks5://…` |
|---|---|---|
| Claude Code | 走代理（要连 `api.anthropic.com`） | 不认，直连 |
| Codex | 走代理（`chatgpt.com`、`api.openai.com`、`github.com`） | 认，但只有一部分连接做了 SOCKS 握手，其余把它当 HTTP 代理用 |
| OpenCode | 走代理（`models.opencode.ai`、`opencode.ai`） | 不认，直连 |
| pi | 走代理（`api.anthropic.com`） | 不认，直连 |

- 四家都认环境变量里的 **HTTP 代理**，自己发往模型服务商的流量会走它。**SOCKS 只有 Codex 认，而且不完整**：要用 SOCKS 出口，得在前面加一层 HTTP 转 SOCKS。
- 代理是**按进程的环境变量**生效的，所以每个终端、每次执行可以各用各的出口。
- **OpenCode 会把访问自己本地服务的请求也送进代理**：`NO_PROXY` 里必须留着 `127.0.0.1,localhost`，否则它启动就卡住。

**AgentSwitch 现在默认给了什么**（`packages/daemon/src/executors/gate.ts` 的 `gateEnv`、`NO_PROXY_HOSTS`；`terminals/launch.ts`）：

- 启动 agent 时默认就设了代理，指向凭据网关：`HTTP_PROXY` / `HTTPS_PROXY`（大小写各一份）`= http://127.0.0.1:8080`，外加网关的 CA（`SSL_CERT_FILE`、`REQUESTS_CA_BUNDLE`、`NODE_EXTRA_CA_CERTS`）和 `SECRET_GATE_HOME`。目的是让它跑的命令发出的请求经过网关，密文在那里换成明文。
- **模型流量故意绕过**：`NO_PROXY` 里列着 `127.0.0.1,localhost`、`anthropic.com`、`claude.ai`、`openai.com`、`chatgpt.com`、`deepseek.com`、`statsig.com`、`sentry.io`。所以各家访问自己的服务商是直连，不经网关。
- 终端里：Claude Code、OpenCode、pi 的进程本身带着这组变量；**Codex 的进程本身不带**，只通过 `shell_environment_policy.set` 给它跑的命令（网关的代理和 CA 到不了 Codex 自己的流量）。

**浏览器是另一套**：共享浏览器（Camoufox）的出口与指纹不走这些环境变量，在它自己的“身份”里设——全部流量先到服务的本地转发层，再直连或交给上游代理（http、https、socks4、socks5 都行，换上游不用重启），见 `docs/browser-v0.md` §7。所以“一个账号一个出口”要分两头配：agent 进程的代理变量，和浏览器的身份。

**对账号切换意味着什么**（待设计）：要让某个账号走指定出口，得改这份 `NO_PROXY` 名单，并决定是经网关转发，还是让那个进程直接指向另一个代理；Codex 要另外给它自己的进程设代理变量。

## 12. 另一个节点的 Agents（2026-11-22）

用户：（设置 › Agents）在这里应该也可以选择节点才对，帮另一个节点点更新。

- **页面**：有别的节点时，页头多一个 `Node` 选择，和 Profiles 页的一样。选了别的节点，下面就是那个节点上装了什么、哪个版本在用、有什么可更新，按钮也都作用在那个节点上。
- **为什么要中转**：找出、安装、更新、删除各家 CLI 的是 Mac 应用自己（§5、§6），不是服务；别的节点连得到的只有服务。所以：
  - 每个节点的应用把自己这一页的全部内容做成一份（`AgentsBoard`：装了的、各家的新版本、选用的、服务启动时用的、正在进行的操作、路径提示、卸载会删哪些），有变化就交给自己的服务（`PUT /agents/board`，另外每隔几秒交一次，服务据此知道应用在）。
  - 别的节点读这一份（`GET /agents/board`，带 `fresh`：15 秒内交过），把按下的按钮发过去（`POST /agents/actions`）。
  - 应用每隔 1–3 秒从自己的服务取走要做的（`GET /agents/actions`，取走即清），照本机按下同一个按钮那样做。没人取的 60 秒后作废：不能过几个小时才突然执行。
- **能发的只有页面上的按钮**：`refresh`、`check`、`use`、`install`、`update`、`delete`、`clean`、`cancel`、`dismiss`、`restart`，带上是哪家、哪一个安装、哪个版本。发来的指向已经不存在的安装时什么都不做。
- **谁能做什么**：交出这一份和取走操作只有本机的应用能做；读和发在远程表里，配对的节点和设备都可以（它们本来就能开终端、装新版）。
- **只在本机有的**：`Show in Finder`、`Show Log` 指向那台 Mac 上的文件，看别的节点时不显示。删除前的确认在按下的这一边问，用的是那一份里的数据。
- 对方的应用没开、或者版本还没有这一节：页面上说明，不显示空白。

做了的：`AgentsBoard.swift`、`AppModel+Agents.swift`（`agentsBoard`、`performAgents`、`shareAgents`）、`AgentsView.swift` 改为画一份 board、`api/agentsBoard.ts`。**没验证**：真的对另一个节点操作——需要那个节点也装上带这一节的版本。

## 13. Grok 和 Antigravity（2026-11-26，用户 #562）

用户：设置 › Agents 里要么没有 Grok 要么没有 agy。这一页原来只列 `AgentCLI` 的四个（Claude Code、Codex、OpenCode、pi）；Grok 和 agy 能开终端、有会话，却没有在这一页。

- **不把它们加进 `AgentCLI`**：那个枚举牵着安装、版本库、删除和 20 多处 switch（Mac 与 iOS）。另做了一个轻的 `AgentExtra`（`AgentSwitchMacCore/Agents/AgentExtras.swift`），只做这一页要的三件事：它在哪、它是什么版本、它自己的更新。
- **排法和其他 agent 一样**：一组一行，`Stable 1.0.92` 下面是 `grok · ~/.grok/bin`，右边是 `Update → 1.0.93`（有新版本时）、`Up to Date`，或者（agy）一个 `Update`。
- **在哪**：先看环境变量 `GROK_BIN` / `AGY_BIN`，再看新终端用的 PATH，最后看它们自己的安装位置 `~/.grok/bin/grok` / `~/.local/bin/agy`。
- **版本**：当前版本问程序自己（`--version`，不碰模型）。最新版本：
  - Grok 自己能报：`grok update --check --json` 给出 `{"currentVersion":"1.0.92","latestVersion":"1.0.93","updateAvailable":true,…}`。这句话是一次网络请求，所以和各家一样最多十二小时问一次，或者按页头的 `Check Now`/`Refresh` 立刻问；问不到时保留上次的号并说明。
  - agy 不给查（`agy update --help` 只有 `Usage of update:`），所以不显示最新版本，只给 `Update`。
- **更新**：跑程序自己的 `grok update` / `agy update`，用新终端那条登录 shell 的 PATH；输出写进这个 agent 的日志（`<logs>/agent-grok.log`、`agent-agy.log`），一行一个阶段（`Updating`），失败留在那一行上，`Show Log` 打开日志、`OK` 收起。一次只跑一个。
- **没做**：没装时只显示 `Not Installed`、不给按钮（不替用户装）；不做 Beta、指定版本、删除；也不把它们的版本放进 AgentSwitch 的版本库。
- **别的节点的屏幕**：这一份也在 `AgentsBoard` 里（`extras`、`extraJobs`），按钮带 `extra: "grok" | "agy"`；服务只是照原样转交，`api/agentsBoard.ts` 的按钮表加了这两个 id。旧版本的应用交来的 board 没有这两个字段，读出来是空的。
- **验证**：Mac 的 `AgentExtrasTests` 用临时目录里的假程序测了：按 PATH、变量、自己的安装位置找到；`--version` 读出；Grok 的 `update --check --json` 读最新、失败时保留上次并说明；`update` 真的跑、输出进日志、退出码非零会失败并说；没装时什么都不给。`swift test` 全量、daemon 的 `agentsBoard.test.ts` 通过。出的图：`-designPreviewOnly agents`（像素与 `-appearance classic` 各一套）里的 `settings-agents-extras*`。**没有验证**：真的跑一次 `grok update` / `agy update`（会改用户装的版本，按要求没跑）；装好的应用里点过；真的对另一个节点操作。

## 14. 设置页新布局（2026-12-23，用户 #4704、#4907）

用户：设置页面里的 profile agent 啥的管理页面弄得太乱了，需要重构一下。原来同一个 agent 的事分在 `Agents`、`Profiles`、`Add-Ons`、`Permissions`、`Environment` 五页里；现在侧栏只有 `Agents`，一层一层进去：

- **列表**：每个 agent 一行——在用的版本、有几个配置、登录状态，有更新时行尾是更新按钮。顶上选节点。
- **一个 agent**：`Profiles`、`Add-Ons`、`Version`（§8 的版本行）、`Options`（ACP、跳过权限等，原在别的页）。
- **一个配置**：登录方式就在这一页里改（账号，或地址、key、模型、API 种类），网络、名字与颜色、只有 Claude Code / Codex 有的项、终端。`Default` 也能写地址和 key（profiles-v0 §3.6），`Save` 在改了东西之后才亮。
- `Profiles`、`Add-Ons` 两个侧栏页没有了；清单和向导里的按钮直接打开那个 agent 的页。别的节点的 Add-Ons 仍只能在它自己那台上管。
- 新页面的文字全用英文（用户 #4061）；服务、节点与系统返回的中文说明经 `SettingsSaid` 映成英文，原话保留在悬停 tooltip 里（#4933）。
- 代码：`AgentSwitchMacCore/Agents/AgentPages.swift`（页的层级、列表行）、`AgentSwitchMacCore/Agents/SettingsSaid.swift`（英文报错映射）、`AgentSwitchMac/AgentSettings/`、`packages/daemon/src/profiles/health.ts`（健康检查按 `apiRev` 防旧 key 结果覆盖新 key）。
- **验证**：Mac `swift test` 全量通过（含 `SettingsSaidTests` 与 `AgentSettingsStateTests`）、`swift build -c release` 通过；daemon `profileHealth.test.ts`、`profiles.test.ts` 与 `tsc --noEmit` 通过。在独立沙盒（`HOME`/`TMPDIR` 隔离、假中转 `127.0.0.1:48419`、编造 key）的真实测试包中，分别跑过 **Pixel** 与 **Classic** 双主题：Agents 列表与各 agent（Claude Code / Codex / OpenCode / pi / Grok / Antigravity）页、Bypass 自动放行开关（Claude Code › Options）、Default 切 API Key（坏地址网页/不可达/401 拒 key/自动补 `/v1` 与 3 模型健康检查）及切回 Agent's Own 确认删 key、Proxy / Session Key / `auth.json` / Install Version / Add-Ons / Delete Version / Clean Up / Restart Service / Reset Identity / Delete Profile（含真删临时配置）、`pi` 与 ACP 离线安装 `.jobError` 整行英文与 tooltip 原文、General 下拉与右键菜单。**未覆盖**：真机联网更新/安装真实 agent、另一在线节点切换与远端操作、真实有终端运行中的 `Continue Terminals As` 与 Codex 旧未隔离配置 `Make Independent`、409 并发冲突实跑（仅单测）、已安装 Add-Ons 的 chip 菜单（沙盒空库）。
