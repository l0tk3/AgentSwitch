# profiles-v0：配置——每个 agent 的多套登录，各带自己的出口与浏览器

## 2026-11-15：Claude Profile 隔离与可选复制

本节覆盖下文旧版「设置与会话链接共用」的描述。`POST /profiles` 创建的 Claude 订阅/API Profile 默认使用隔离目录；已有 Profile、Default 和 Codex 不自动迁移。

- 凭据：非 Default Claude 启动时清除继承的 Anthropic/Claude 与云供应商认证变量。隔离 Profile 只保留基础进程环境变量，再注入当前 Profile 的配置、代理和终端通信变量。`HOME` 仍是用户自己的：隔离的是配置目录（`CLAUDE_CONFIG_DIR`，钥匙串里的登录也按它分条）与环境变量，不另造家目录。2026-11-15 起不再换 `HOME`：私有家目录挡不住按路径读文件和钥匙串，却让 macOS 在每次存登录时弹「Keychain Not Found」、每个配置各攒一份 npm 等缓存（一个配置一天 300 MB 余）、终端里的 git/ssh 找不到用户的设置。旧配置留下的 `system-home` 目录不再使用，可删。独立 settings 中由用户明确添加的配置仍生效。
- 配置：`home/settings.json`、`home/.claude.json` 从空对象开始，MCP、插件、指令均不链接到本机配置；创建时可勾选从 Default 复制配置。启动使用 `--setting-sources user`，不自动加载工作项目中的 settings。系统管理员管理的策略仍由 Claude 自己执行。
- 会话：projects、history、plans、todos、file-history、memory 保存在该 Profile 的目录。AgentSwitch 的历史列表汇总这些目录，但 Claude 本身不共享它们。
- 文件：所有 Profile 与 Default 一样在新建终端时自由选择项目目录；服务端不再覆盖 cwd，也不要求把项目搬进专属 workspace。旧 workspace 中的文件原样保留。配置、会话、记忆的目录仍独立。
- 复制：创建界面自动读取目标节点 Default 的可复制内容，Skills、MCP、Commands、Agents 可整组勾选或逐项勾选，CLAUDE.md、模型与界面偏好可单独勾选。默认均不勾选，不需要手写路径。`GET /profiles/claude-code/copy-options` 只返回名称/可用性，不返回凭据或内容；`POST /profiles` 的 `copyFromDefault` 指定所选内容。技能/指令/Agents 为只读副本，拒绝符号链接和特殊文件；MCP 复制被选服务的完整配置（界面提示可能包含凭据），偏好只复制白名单字段，不带 env、hooks、身份或登录。副本不会与 Default 同步。原 sharedSkills 请求仍兼容。
- 浏览器：按 Profile 使用独立持久化目录、Cookie 和缓存；包括无代理的隔离 Profile。独立浏览器不可用时拒绝启动，不退回共享浏览器。

跨 Profile 的 Resume As / Continue As 必须确认「会传递旧上下文」，API 请求携带 `allowContextTransfer: true`。Claude Code 的会话换 Profile 继续时，把这一条会话的记录**移**到目标 Profile 并**换一个新的会话 ID**（2026-11-22 起，共享会话的 Profile 之间也一样，那时是原地改名；此前跨隔离边界是复制成新 ID、原记录保留，等于分叉：一段对话在列表里两条，各缺对方后来说的，再点一次又多一条；共享的 Profile 之间则沿用同一个 ID）。一段对话始终只有一条记录；两个账号不会发出同一个会话 ID。记录里只改每行自己的 `"sessionId"`，其余原样，连同按 ID 存在它旁边的子代理记录、文件改动历史、会话环境和待办一起移（`profiles/context.ts` `moveClaudeSession`）；按 ID 命名的都改成新 ID，用户在这里给会话起的名字也跟过去。之后原 Profile 要继续，同样是移回来（再换一个 ID），带着这期间说过的全部内容。Codex 的会话不动：它的 ID 在文件名和记录头里，换了它自己的库对不上。移动放在一切可能拒绝启动的检查（代理、登录、别处是否开着）之后，被拒绝的启动不动记录。不移身份、设置、记忆、其他会话或工作文件。消息内原有路径、代码、工具输出不会被脱敏；引用的附件和子代理文件不自动搬运。

**Codex 的隔离 Profile（2026-11-22）。** 此前 Codex 的账号配置只隔了登录：`config.toml`、`AGENTS.md`、技能、规则、提示词、插件和会话都链接到 `~/.codex`（§6.2）。现在 `POST /profiles` 新建的 Codex 账号配置和 Claude Code 的一样有一个完全自己的目录（`isolated`）：什么都不链接，`sessions`、`archived_sessions` 是它自己的；新建时可以从这台机器自己的 Codex 复制一份 `config.toml`、`AGENTS.md`、`skills`、`rules`、`prompts`、`plugins`（`copyCodex`，可选项由 `GET /profiles/codex/copy-options` 给出名字；只复制普通文件和目录，链接不跟、不带；登录、会话、状态库从不复制），之后不随 Default 变化，启动前也不再补链接（`keepLinked`）；导入 auth.json 同样不链接任何东西。终端的环境只留基础变量（与 Claude Code 的隔离配置同一份白名单，`HOME` 仍是用户自己的）。会话列表把这些目录一并读（`codexProfileSessions`），线程名按记录所在的那个家目录的状态库读。跨 Profile 继续且有一边是隔离的：线程的记录文件（一个线程可能有几个）原样移到目标的 `sessions` 下同样的日期目录里，**ID 不变**——Codex 的 ID 在文件名、记录头和它自己的库里，换了就成了另一个线程；实测 0.171：全新的家目录里放进一个别处的 rollout，`thread/read` 按 ID 读得到。已有的 Codex 配置不迁移（仍是链接的那种）；按 key 付费的 Codex 配置仍在 `~/.codex` 里运行，没有隔离。

**Codex 的 key 配置也隔离，旧配置可改成独立（2026-11-29，用户 #858：AGENTS.md、skills、rules、prompts、plugins 和会话记录也按照 Claude 的方式做）。**
- **新建 key 配置**：和账号配置一样有自己的目录（`isolated`）。`sessions`、`archived_sessions` 是它自己的，`AGENTS.md`、`skills`、`rules`、`prompts`、`plugins`、`config.toml` 都不链接。新建时可以勾「从本机 Codex 复制」（`copyCodex`，默认都不勾）。
  - key 照旧由它自己向服务取，地址和中转模型目录（§3.6.1 的 `model_catalog_json`）也照旧带上。
  - 在自己的目录里启动时，不再强制用 OpenAI 自己的 provider，用的是 key 的那个。
  - 新目录里还没有 Codex 自己的 `models_cache.json` 时，模型目录的格式取本机 `~/.codex` 的那份。
  - 旧版界面不传 `copyCodex` 时，仍和以前一样在 `~/.codex` 里运行。
- **旧配置改成独立**（`POST /profiles/codex/:id/isolate`，Mac 上配置行菜单里的 `Make Independent…`，确认一次）：适用于 2026-11-22 以前建的链接型账号配置，以及在 `~/.codex` 里运行的 key 配置。不自动迁移，用户点了才改。
  - 每个指向 `~/.codex` 的链接只删链接本身（`unlinkSync`），从不删它指向的东西。
  - 勾中的项（`carry`，确认框里默认全勾，免得突然少了东西）复制一份当前内容过去；没勾的就空着。
  - `sessions`、`archived_sessions` 变成它自己的空目录。
  - 服务记下的「在这个配置下开过的线程」（`sessionProfiles`），把记录从 `~/.codex/sessions` 移到它自己的 `sessions` 下同样的日期目录，**ID 不变**（`moveCodexSession`，和跨配置继续时的移动是同一套）。拿不准归属的线程留在原处。
  - `~/.codex` 里除了这些被移走的线程，别的都不改、不删。
  - 有 Codex 终端在这个配置下运行时拒绝（409），因为它正写着线程。确认框里可以先结束这些终端再改（`endTerminals`）。
  - 已经独立的配置再点一次，什么也不做。
- 改完以后：会话列表读它自己的 `sessions`（`codexSessionRoots` 按 `isolated` 收），Add-Ons 页按它自己的目录列，Resume As / Continue As 跨配置时照常移动线程。
- 验证：daemon `tests/codexIsolate.test.ts`，全部用临时目录：新建 key 配置的目录和复制、启动参数（provider 和模型目录）、链接型配置改独立后的链接、复制、线程移动，以及 `~/.codex` 原样、key 配置改独立、接口拒绝未知配置和不认识的复制项。Mac `CodexIsolateTests`，图 `-designPreviewOnly profiles` 里的 `codex-isolate*.png`。

**非 Default 配置下 agent 不上报自己的情况（2026-11-22）。** 查过 Claude Code 2.1.330 的二进制与 Codex 0.171.0 的源码：两家默认都不把取自硬件的标识发给厂商，各自的随机标识（`userID`、`installation_id`）在配置目录里、已按配置分开；能把同一台机器上的两个配置连起来的是遥测里的机器特征和仓库信息。能用开关关掉的现在都关：Claude Code 在任何有自己目录的配置下设 `DISABLE_ERROR_REPORTING=1`（进程环境与叠加的 settings 的 `env` 各一份，同 `DISABLE_TELEMETRY`；遥测本身仍由 §3.7 的开关管）；Codex 在任何非 Default 配置下带 `-c analytics.enabled=false -c feedback.enabled=false -c check_for_update_on_startup=false`（`launch.ts` `CODEX_QUIET`；用启动参数而不写 config.toml，因为旧配置的 config.toml 是链接到本机那一份的）。Default 不动。开关管不到的仍然会发：每次请求里的当前目录（含用户名）、Claude Code 提示词里的 git 用户名与分支和提交、Codex 请求元数据里的仓库根路径与远程地址和提交哈希、系统版本与架构。

**Add-Ons：每个配置装了什么（2026-11-22，第一版，仅 Mac、仅本机）。** 用户：每个agent的 mcp和skill 有什么管理方式吗……可以选中profile输入安装mcp的命令给指定profile安装mcp然后可以指定profile禁用 删除mcp。样子见 `docs/design/concepts/profile-addons.html`（三稿：一稿是对比表，配置一多就排不下；现在左边是可过滤、可勾选的配置列表，右边勾一个是带开关的清单，勾多个或不勾是每项一行、写明在几个配置里）。设置侧栏 `Add-Ons`（`AddonsView.swift`），服务 `profiles/addons.ts` 与 `GET /profiles/addons?agent=`、`POST /profiles/addons/{mcp/install,mcp/remove,mcp/switch,copy,remove}`（改动只收本机请求）。
- 读：直接读配置自己的目录，只出名字。Claude Code 的 MCP 在 `.claude.json` 的 `mcpServers`（本机那份在 `~/.claude.json`，配置的在它目录里），skills / agents / commands 是目录里的文件，插件读 `plugins/installed_plugins.json` 与 `settings.json` 的 `enabledPlugins`；Codex 的 MCP 问它自己（`codex mcp list --json`，0.1 秒），skills / prompts / rules 是文件。MCP 的命令里像密钥的词打码，环境变量和请求头只给个数。目录是指向 Default 的链接的那一类标 `Shared`，要改去 Default。
- 装 MCP：输入 agent 自己的命令（`claude mcp add …` / `codex mcp add …`），不经 shell，按词拆开后在每个选中的配置名下各跑一次（`CLAUDE_CONFIG_DIR` / `CODEX_HOME` 指向它，环境只有 PATH、HOME 等几项）。Claude Code 的一律加 `-s user`：它默认的 scope 是“当前目录”，而这里没有哪个终端会在那个目录里。只认 `mcp add`（Claude 另认 `add-json`），名字 `browser` 留给 AgentSwitch 自己。
- 删 MCP：同样由 agent 自己删（`claude mcp remove <name> -s user` / `codex mcp remove <name>`）。它们自己的文件自己写，运行中的 agent 也在不停改写，这里不直接动。
- 停用 MCP：Claude Code 对用户级的服务没有开关，所以停用是把定义用 `mcp remove` 取出、整份记在配置旁边的 `addons.json`（0600），启用时用 `mcp add-json <name> -`（定义走 stdin，不进进程列表）放回去；Codex 有 `enabled` 但没有改它的命令，所以只记名字，终端启动时带 `-c mcp_servers.<name>.enabled=false`——只对 `config.toml` 里还在的名字带，给一个已不存在的名字带这个参数会凭空造出一个只有 `enabled` 的服务，Codex 就起不来了（`invalid transport`）。因此 Codex 的停用只在 AgentSwitch 开的终端里生效，且对之后开的终端生效。
- skills、agents、commands、prompts、rules：在配置之间按文件复制（原样，不覆盖已有的，不跟链接）和删除；链接到 Default 的那一类不能复制进去也不能从那里删。插件只列出，不在这里装和删（agent 自己的 `/plugin`，或 `Copies…`）。
- 实测（真的 `claude` 2.1.330 与 `codex` 0.171.0，临时目录）：安装 → 停用 → 启用 → 删除各走了一轮，两家都通。没做的：别的节点上的 Add-Ons、iPhone 上的这一页、Dispatch 的 Extensions 与它互通。
- **六个 agent（2026-11-26，用户 #567）**：页面顶上一排分段 `Claude · Codex · OpenCode · pi · Grok · agy`（原来在左栏里，六个排不下，挪到整页上方一行）。OpenCode、pi、agy 只有 `Default`（本机自己的目录），Grok 每个配置一个 `GROK_HOME`。各家在本机的放法（2026-11-26 实测：OpenCode 2.3.2、Grok 1.0.92、agy、pi 1.6.1，只看键名）：
  - OpenCode：`$XDG_CONFIG_HOME/opencode/opencode.json`（没有就 `opencode.jsonc`、`config.json`）。2.x 的 `opencode mcp add --global` 写在 `mcp.servers.<名字>`（`type: local` 时 `command` 是数组、环境叫 `environment`；`remote` 是 `url` + `headers`），老版本直接在 `mcp.<名字>` 下，两种都认。装用它自己的命令（一律加 `--global`）；它没有删和停用的命令，所以直接改文件：删掉那一项，停用写 `enabled: false`、启用去掉这个键。带注释的 `.jsonc` 只读不改（改写会丢注释），在界面上报原因。skills / agents / commands 是 `skills/`、`agents/`（或 `agent/`）、`commands/`（或 `command/`）下的文件。
  - pi：没有 MCP（页面上不出 `MCP Servers` 和 `Install MCP…`）。`PI_CODING_AGENT_DIR`（默认 `~/.pi/agent`）下的 `skills/`、`prompts/*.md`、`extensions/`（`.ts` 文件或目录，按原名）。
  - Grok：都用它自己的命令，在配置的 `GROK_HOME` 下跑：`grok mcp list --json`（只取 `scope` 为 `user` 的）、`grok mcp add`（一律 `-s user`）、`remove -s user`、`enable` / `disable`（它自己在 `config.toml` 里记 `enabled` 和 `disabled_mcp_servers`）。skills、`agents/*.md` 是文件，`plugins/` 只列出。
  - agy：`<gemini 目录>/config/mcp_config.json` 的 `mcpServers`（地址可能叫 `serverUrl`，停用是 `disabled: true`）直接读；改用它自己的 `agy mcp add / remove / enable / disable`（设了 `AGENTSWITCH_AGY_HOME` 时带 `--gemini_dir`）。skills、`rules/*.md`、`global_workflows/*.md` 与 `workflows/*.md` 是文件（两个 workflow 目录合成一类 `Workflows`）。插件不列（`agy plugin list --json` 在这台 Mac 上是空的，没见过它的格式）。
  - AgentSwitch 自己放进去的服务（Codex 的 `browser`、Grok 的 `chatroom`、agy 的 `agentswitch`）不列出，也不许用这几个名字装。
  - 跑这些命令时都关掉它们自己的更新检查（`OPENCODE_DISABLE_AUTOUPDATE`、`GROK_DISABLE_AUTOUPDATER`、`AGY_CLI_DISABLE_AUTO_UPDATE`）。
  - 验证：daemon `tests/addons.test.ts` 用临时目录和假程序把四家的列、装、停用、启用、删、复制各走一遍；真 `opencode`、`grok`、`agy` 在临时目录里跑过 `mcp add / disable / list` 看它们写出什么（上面的格式由此而来）；本机真实配置只读列了一次（Grok 列出用户自己的一个 MCP，其余三家为空，与磁盘一致）。没做：在本机真实配置上装 / 删（按要求不碰）、装好的应用里点一遍。

删除隔离 Profile 会删除它自己目录内的历史和文件，界面会明确提示；用户选择的外部项目目录不删除。旧 Profile 的共享记录仍保留。

这是配置、目录和启动环境隔离，不是 OS 沙箱或网络防火墙。同一系统用户的进程仍可能通过绝对路径读取其他文件，或自行 chmod 修改只读副本；相同账号、出口 IP 与内容也可能被服务端关联。此变更不会安装应用、切换运行版本或修改已有 Profile 数据。


2026-11-14：Profiles 设置页增加 Node 选择，管理本机或已配对节点的 Profile、API Key、Session Key、代理、Codex auth.json、颜色和遥测，并在目标节点检查健康。凭据以目标节点 /gate/pubkey 返回的公钥加密，不使用本机公钥；auth.json 通过已配对的 TLS 通道写入目标目录。切换节点重新创建页面状态，错误不会回退到本机。身份重置仍只允许本机。旧节点需先更新 daemon 才支持新增管理接口。

2026-11-14：Codex Default 同样支持独立代理与浏览器。每个 Codex Profile 可粘贴导入 auth.json；Default 写入 ~/.codex/auth.json，其他配置写入自己的 home，原子替换且权限为 0600。导入取代该配置原有 API Key 设置，后续终端强制使用文件凭据；不修改共享 config.toml。仅本机可导入，有该配置的终端运行时拒绝替换。构建新版本后必须等用户明确允许才能安装、切换。

2026-11-14：设置拆分为 Agents（CLI 安装、版本、更新）和 Profiles（账号、代理、密钥、身份重置）。Profiles 每行提供 Check Health，结果保存在服务内存中并标明检查时间。订阅配置使用自己的登录目录和代理查询用量；Claude 使用现有轻量 rate-limit 探测，可能消耗少量额度，Codex 查询 account/rateLimits/read。API 配置经自己的代理请求模型列表，无生成请求；缺少模型列表标为 Unknown，不能据此认定健康。检查不自动轮询；同一配置并发请求合并，错误输出不包含凭据或供应商响应正文。

2026-11-14：Claude Code 的 Default 行增加 Proxy、Session Key 和 Reset Identity。代理与 session key 密文保存在 AgentSwitch 的配置库；Default 继续使用原来的 Claude 家目录。配置代理或 session key 后，终端使用独立的 `claude-code.default` 浏览器，隔离登录态与指纹，并随 Default 的代理出网，浏览器列表也显示它。Reset Identity 仅移除 `~/.claude.json` 的 `userID`、`machineID`、`oauthAccount`，保留所有其他字段；仅本机可操作，有 Default 终端运行时拒绝。它不删除登录凭据，账号资料可能再次写回。

2026-11-22：登录凭据跟着配置走。Claude Code 在 Mac 上把登录放在钥匙串里而不在配置目录里：自己的那份叫 `Claude Code-credentials`，别的配置目录各一条 `Claude Code-credentials-<目录路径 sha256 的前 8 位>`（对着这台 Mac 上的记录核过）。之前删除配置只删目录，钥匙串里那条留着；`Reset Identity` 也明说不清登录。现在：删除 Claude 的配置时把它那一条一并删掉；`Reset Identity` 同时删掉 Default 的那一条，之后要重新登录（用户：我点这个的时候也要清理掉钥匙串里的东西）。只删记录，不读里面的内容；别的系统上删的是目录里的 `.credentials.json`。测试里造出来的服务不接这一步，碰不到这台 Mac 的钥匙串。

2026-10-07 用户：接下来要构思一下账号切换相关的问题。2026-10-08 用户：安全网关功能可以只留在dispatch里，感觉正常session里用不到，代理留着后面用；然后要集成类似于cc switch的功能，几个agent分开管理，要做到可以一键切换不同设备指纹的另一套配置，可以先做cc 的，然后可以指定每个profile的代理，http代理；然后不同的profile绑定不同的camufox 浏览器指纹，如果指定代理那对应的camufox也跟着走对应的代理；右下角加一个浏览器小图标点击可以打开对应浏览器；但是这样设计的话 其他agent和浏览器对应的关系、浏览器页面展示什么 切换配置是否影响官方app使用 其他agent的配置切换怎么设计还没想好，你帮我完善一下想法。

同日，讨论中先后：dispatch里留着全套网关能力；我想让你完善设计，不是直接改代码，还在讨论雏形阶段；有的人只改cc不改codex怎么处理；浏览器怎么管理呢 三个维度 不同agnet、不同账号、不同项目文件夹；这几个agent的profile需要分开，不能一个身份把他们全包起来。

**本文是草案，还在讨论雏形：没有演示页，没有代码，§8 也没有动。** 标“已定”的是用户定的，其余都是提议。相关事实见 `docs/agents-v0.md` §11（四家认不认代理）、`docs/browser-v0.md` §7（Camoufox、身份、转发层）。

## 0. 要点

- **一个配置（Profile）属于一个 agent，自带三样：登录、出口、浏览器。** 出口（直连或一个代理）和浏览器（一份指纹、它自己的登录态）合起来叫这个配置的**身份**；agent 的进程和那个浏览器用同一个出口，所以“指定了代理，浏览器也跟着走”。
- **身份不共用，更不跨 agent**（已定）：没有哪个身份把几个 agent 的配置包在一起。一个配置自己的身份只属于它自己。
- **没有自己身份的配置用“这台 Mac”的**：真实的指纹、现在那一个浏览器、这台 Mac 的出口。各 agent 的 `Default` 配置起初都是这样——也就是今天的样子。它不是谁建出来的身份，就是这台机器本身（要不要连这一处也分开，见 §10 的 5）。
- **切换不改你机器上原有的那一份**（已定）。配置是另开的家目录，由 AgentSwitch 在启动 agent 时用环境变量交给它（`CLAUDE_CONFIG_DIR`、`CODEX_HOME`……）。`~/.claude`、`~/.codex` 不动，所以官方 App 和你自己在别的终端里打的 `claude`、`codex` 不受影响。这和 cc switch 相反：它是把选中的那份配置拷进 `~/.claude`、`~/.codex`，全机一起换。
- **“设备指纹”对命令行 agent 来说就是家目录里的那几个随机标识**，换一个家目录就是一套新的，不需要伪造什么（§2）。本文只做隔离，不做伪装（§9）。
- **每个 agent 各管各的配置**（同 cc switch 的分栏），都有一份 `Default`——就是这台 Mac 上原有的那一份。每个 agent 有一个“当前配置”，新开的终端用它；开着的终端不变。什么都不建的人，一切照旧。
- **安全网关只留在调度里**（已定，§8）：终端就是终端，多出来的只有配置这一样。
- **先做 Claude Code**，再做自己的身份（出口与浏览器），再做其他 agent，最后才是调度任务。

## 1. 模型

```
Claude Code                              Codex
  Default ── 这台 Mac 的身份 ──┐           Default ── 这台 Mac 的身份 ──┐
  Work ───── 自己的身份        │           Team ───── 自己的身份        │
  Relay ──── 这台 Mac 的身份 ──┤                                        │
                               └──────── 这台 Mac ──────────────────────┘
                                         （真实指纹 · 现在那个浏览器 · 这台 Mac 的出口）

配置 Profile = 登录（一个家目录：账号或供应商、设备标识）
             + 身份：这台 Mac 的，或自己的（一个出口 + 一份指纹的浏览器）

终端 = agent + 配置 ──▶ 进程的家目录、进程的出口、它的浏览器工具连到哪个浏览器
```

- **自己的身份只属于一个配置**。没有“选用别的配置的身份”这回事，所以不同 agent 的配置之间、同一个 agent 的两个配置之间，都不会共用一个自建的浏览器或出口。
- **这台 Mac 的身份**就是现在那一个（browser-v0 §7.3 的 `identity.json` 与 `browser-profiles/main-camoufox`）：指纹默认是这台机器真实的那份，出口默认直连。用它的配置之间看上去就是同一台机器，这本来就是事实。
- **默认值**：
  - 各 agent 的 `Default` 配置：这台 Mac 的。可以改成自己的——比如只有一个 ChatGPT 账号，但想让它固定走某个代理、有自己的浏览器。
  - 新建**订阅登录**的配置：自己的（一份新指纹，出口另填）。Camoufox 没装时只能先用这台 Mac 的，装了再改。
  - 新建 **API 供应商**的配置：这台 Mac 的——它按密钥认人，不在浏览器里登录；要它走别的出口时改成自己的。
- **有自己的出口，就有自己的浏览器**：给一个配置填了代理，它就是“自己的身份”。浏览器要跟着出口走，而一个浏览器只有一个出口。（这台 Mac 的出口在 `Browser` 页它自己那一组里设，对所有用它的配置生效。）
- **自己的身份要先装 Camoufox**：没装时浏览器是本机的 Chrome（后备），没有指纹与代理可设，只有这台 Mac 的那一个。**只是多几个账号、不在乎指纹和出口的人，不需要它**：配置照建，登录照旧开在你自己的浏览器里。
- **指纹一律是 macOS 的**：命令行 agent 上报的系统是这台 Mac，浏览器若自称 Windows，两头对不上。这台 Mac 的指纹是真实的那份，配置自己的是生成的另一份。
- 一个终端**启动时**定下它的配置与身份，之后不变；改一个配置的身份，只影响之后新开的终端。
- **只给一个 agent 建了配置的人**（用户：有的人只改cc不改codex怎么处理）：不用处理。没建过的 agent 只有 `Default`，照旧用这台 Mac 的；换 Claude Code 的当前配置，Codex 的账号、出口、浏览器都不动。**出口跟着账号走，不跟着“现在切到了哪个”走**，没有“全机当前身份”这回事。只有 `Default` 的 agent，界面上不出现任何配置的东西。

## 2. 一个配置里有什么

每个 agent 的“一套”（2026-10-08 从各家程序里读到的）：

| agent | 家目录怎么给 | 里面认人的东西 | 登录 |
|---|---|---|---|
| Claude Code 2.1.292 | `CLAUDE_CONFIG_DIR` | `.claude.json` 里的 `userID`、`machineID`（都是首次运行时生成的 64 位随机十六进制，不取硬件）、账户信息；登录凭据在钥匙串里**按配置目录另存一条**（服务名带目录的哈希） | TUI 里 `/login`（开浏览器），或 API 密钥 / 地址 |
| Codex 0.162 | `CODEX_HOME` | `auth.json`、`installation_id`（随机 UUID，随请求发出） | `codex login`（开浏览器），或 API 密钥；供应商在 `config.toml` |
| OpenCode 2 | `XDG_DATA_HOME`（连同 CONFIG / STATE / CACHE） | 它的库 | `opencode auth login` |
| pi | `PI_CODING_AGENT_DIR` | `auth.json`、`models.json` | 它自己的登录或密钥 |
| Grok 1.0.92 | `GROK_HOME`（默认 `~/.grok`） | `auth.json`（顶层一个 map，账号在其中一项的 `email` 里，只读这个字段）；目录里还有设置、信任的文件夹、会话、钩子 | 在那个目录里启动 `grok`，它自己开登录界面（浏览器），或 `GROK_HOME=<目录> grok login` |
| Antigravity CLI 1.5.17 | 没有环境变量；只有 `HOME`，或隐藏的 `--gemini_dir` | 登录在系统钥匙串里，**只有一条**，换了目录还是同一个账号 | `agy` 里用浏览器登录 Google 账号 |

五家都能靠环境变量换家目录，都不需要改它们的默认目录。**Antigravity 不行**（2026-11-26）：它的登录不跟目录走，换目录换不了账号，所以账号只有 `Default` 那一个（没有账号信息，没有额度）；等它的登录能按目录分开再说。2026-11-27 起它可以另建**按 API key 付费的配置**（§6.4），所以 `creatable: true`、`kinds: ["api"]`：New Profile… 有了，里面没有“再登一个账号”。

**家目录里的东西分三类**（以 Claude Code 为例，其余同理）：

| 类 | 是什么 | 怎么放 |
|---|---|---|
| 账号与设备的 | `.claude.json` 里认人的字段、凭据（钥匙串）、遥测状态 | 每个配置各一份 |
| 你自己的 | `CLAUDE.md`、`skills/`、`commands/`、`agents/`、`plugins/`、`keybindings.json`、`output-styles/`、`settings.json` | 与 `Default` 共用（链接过去） |
| 会话的 | `projects/`，以及跟着会话走的 `file-history/`（回退用）、`todos/`、`plans/` 等 | 与 `Default` 共用（已定） |

这里的“共用”都在**同一个 agent 的几个配置之间**，不跨 agent。

- **会话共用**（已定）：同一个 agent 的任何配置都能续接它的任何会话，官方那边也都看得到；几个账号的会话在一个目录里。
- **`settings.json` 提议共用**：权限规则、hook、状态行是你的东西，不该每个配置各调一遍。配置自己的那几项——供应商的地址、模型名、取密钥的办法、出口——由 AgentSwitch 在启动时另叠一层（它本来就给每个终端带一份 `--settings`，优先级高于你的那份）。要注意的一种情况：你的 `settings.json` 里若已经写着别家的地址或代理（cc switch 就是写在这里的），共用之后会漏进每个配置，所以启动那一层必须把这几项逐个盖掉——能不能盖干净要实测（§11）。
- **`.claude.json` 里不认人的部分**（主题、已信任的文件夹、用户级的 MCP 服务器）没法共用——它和认人的字段在同一个文件里。新建时从 `Default` 带过来一次，认人的字段留空让它自己生成；之后在某个配置里新信任的文件夹只记在那个配置里。这是这个设计里一处不整齐的地方。

**没弄清的**：Claude Code 的程序里带着一段标准的 OpenTelemetry 主机探测（读硬件 UUID 与主机名），它是否随默认的遥测发给 Anthropic，没有查实（§11）。即使会，它也不在“换家目录”能管到的范围里（§9）。

## 3. 用起来是什么样

**在哪里管**：设置窗口的 `Agents` 页（agents-v0 §8）。每个 agent 一组，现在组里是“装了哪几个版本、用哪个”；下面加一段 `Profiles`，样子相同——每行一个配置，行首的单选标记就是“当前配置”。各 agent 的这一段互不相干。

```
Claude Code
  Profiles
  ◉ Default     Max · you@…          This Mac
  ○ Work        Max · work@…         Own · http · Tokyo      ▸
  ○ Relay       api.example.com      This Mac                ▸
    New Profile…

Codex
  Profiles
  ◉ Default     Pro · you@…          This Mac
    New Profile…
```

- **新建**：名字；登录的种类（`Subscription` / `API Provider`）；身份（`This Mac` / `Own`）。选 `Own` 时两栏：出口（`Direct`，或代理的地址、用户名、密码）与指纹（生成好的一份，可 `New Fingerprint`）。API 供应商多三栏：地址、密钥、模型名。
- **登录**（订阅类）：`Sign In` 在这个配置下开一个终端跑它自己的登录（已做的是 §3.1：没登录的配置开终端就从登录开始，没有单独的 `Sign In` 按钮）。配置有自己的身份时，登录页开在**它自己的浏览器**里（§5），于是登录发生在对的指纹和出口下；用这台 Mac 的身份时，照 agent 原来的做法开在你自己的浏览器里。登录后这一行写出账号与套餐。
- **一键切换**（2026-10-09 作废，见 §3.3：配置改在新建终端、恢复对话的地方选）：点行首的单选标记，或菜单栏面板里每个 agent 一行的 `Profile ▾`。换的是这个 agent 的“当前配置”：之后**新开的**终端用它，开着的不动，别的 agent 不动。
- **新建终端**：这个 agent 有不止一个配置时，面板里多一行 `Profile`，默认是当前的，这一次可以另选。
- **终端上看得到**：这个 agent 有不止一个配置时，列表里那一行和状态栏的 `claude · Opus 5.5` 之间多写配置名（`claude · Work · Opus 5.5`，在 `Default` 上的也写）。
- **`Continue As ›`**（换个配置接着做，只在同一个 agent 的配置之间）：关掉这个 agent 进程，用另一个配置的家目录续接同一段会话——“这个额度用完，换一个接着干”。两个配置是同一家的账号时直接续；一边是订阅、一边是别家转发的供应商时，记录里带签名的思考内容对方未必认，先压缩上下文再续（§11 要实测）。
- **续接一个结束了的终端**：默认用它原来的配置，不是当前配置。
- **不做自动轮换**：不替你在额度用尽时自己换号。
- **删除**：退出登录（删掉它在钥匙串里的那一条）、删掉它的家目录和它自己的身份（连同那个浏览器里的登录态）；共用的会话记录留着。
- **手机**：看得到每个终端的配置、新建时选、切换当前配置、`Continue As`。新建配置、登录、填代理密码先只在 Mac 上（同“跳过权限只能在 Mac 上选”的做法）。（2026-10-09：配置的代理手机上也能设了，见 §4.2；新建、删除、登录、颜色仍只在 Mac。）

### 3.1 没登录的配置，开终端就从登录开始（2026-10-09）

用户切到一个新建的配置开终端，Claude Code 直接进了对话界面，标题栏写 `API Usage Billing`（用户：我切换没登陆的配置之后进入cc直接说是api usage？）。查实：那不是在按 API 计费——Claude Code 自己说这个目录“未登录，认证方式：无”，环境、设置、钥匙串里都没有 key；`API Usage Billing` 只是它没有订阅登录时标题栏的默认字样，旁边那行 `Not logged in · Run /login` 被用户自己的状态栏挤掉了。它没有带人去登录，是因为新建配置时把“已完成初次设置”带了过去（§2，免得每个配置重走一遍主题之类的引导），引导里的登录那一步也就一起跳过了。

定下的做法（用户：没登陆的配置名下开终端 自动先进入登陆流程）：

- **问 agent 自己**：在一个配置名下开终端之前，服务在这个配置的目录里跑一次 `claude auth status`（`src/terminals/signIn.ts`），它答 `loggedIn: false` 才算没登录。登录放在哪里（钥匙串里按目录分的一条）只有它自己知道，服务不去猜。实测 0.1 秒。它没答（老版本没有这个命令、超时）就当不知道，照常开。
- **没登录就从 `/login` 起步**：启动命令的最后多一个参数 `/login`——Claude Code 把它当成第一句输入，开出来就停在登录方式的选择上（真的 Claude Code 2.1.294 上看过：`Select login method: 1. Claude account with subscription…`）。之后和手敲 `/login` 一样：有自己浏览器的配置，登录页开在它的浏览器里（§5.1）。续接一段会话时也一样，不然续上了也做不了事。
- **只问该问的**：`Default`（这台 Mac 自己的，没登录时 Claude Code 自己会走它的引导）不问；用 key 的配置（`API Provider`）没有人可登录，也不问。
- **先查出口再问登录**：有代理的配置，出口不通时终端根本不开（§4.1），也就不会走到这一步。
- Agents 页那一行本来就写 `Not Signed In`，不变。

脚本 `packages/daemon/scripts/profile_signin_probe.ts` 用真的 Claude Code 在临时目录里走一遍（不输入任何东西、不登录）。

### 3.2 配置的颜色；它名下运行的终端带同色的亮点（2026-10-09）

用户：给profile加上配色，活跃的某个profile的session加上同配色的亮点。

- **每个配置一个颜色**，`Default` 没有（它是这台 Mac 自己的，不标就是它）。新建时自动给一个同一个 agent 里还没人用的；六个用完了再从头轮。可以在 Agents 页点名字前的圆点换。早先建的配置在第一次读到时补上颜色并记下。
- **六个颜色按名字存**（`violet · sand · mint · orchid · olive · slate`，`src/profiles/store.ts` 的 `PROFILE_COLORS`），长什么样由各端自己定（深 / 浅两套，Mac 的 `ProfileColor`、iPhone Kit 的 `ProfileColor`）。**都不是状态色**——不用青（busy）、琥珀（waiting）、绿（ok）、红（failed），也不用信号粉和强调蓝；见 ui-v0 §7.2.11。
- **亮点**：在一个非 `Default` 配置名下、**还在运行**的终端，带一颗这个配置颜色的小亮点——Mac 的终端列表（行尾，agent 标记的左边）、底栏（agent 标记和 `claude · Work · …` 之间），iPhone 的终端列表（同样在行尾）。结束了的终端不带：亮点说的是“现在有东西在这个配置名下跑”。经典外观是圆点，像素外观是方点，都带一圈同色的光。
- **换颜色**：`PUT /profiles/:agent/:id/color`（只在 Mac 上）；开着的终端的亮点跟着变，不用重开。
- 配置自己的浏览器在 `GET /browsers` 里也带上了颜色，Browser 页还没有用它。
- 没做：网页终端页、手机上显示配置名。

### 3.3 配置在开终端的地方选，不再有“当前配置”这个开关（2026-10-09）

原来的做法（§3 的“一键切换”）：每个 agent 一个“当前配置”，在设置里点单选切换，之后新开的终端和恢复的对话都用它。用户问清楚这套逻辑之后提出：切换profile的逻辑换一下，新建窗口、恢复对话的时候指定profile怎么样；看过下面的方案：可以，就这样办。全局开关的毛病是它是个看不见的状态——容易忘了当前是谁，恢复一段旧对话时还会悄悄换了账号。

- **新建终端**：面板里多一行 `Profile`（Mac 与 iPhone 都有），只在这个 agent 有不止一个配置时出现；默认选中**上次新建时用的那个**，所以不想选时还是一步开出来。服务记着这个“上次用的”（就是原来的 `current` 字段，含义变了）；新建请求带 `profile`，不带时用它。
- **恢复对话**：点一下仍然直接恢复，**回到这段对话上次所在的配置**。想换账号接着干，用 `Resume As`——Mac 是对话行的右键菜单里的子菜单（标着它自己的那个），iPhone 是长按菜单里的 `Resume As <名字>`。换过之后，这段对话“上次所在的配置”就是新的那个；`Resume As Default` 把它带回这台 Mac 自己的登录。分叉、文件夹没了另选一个、对话在别处开着改分叉，这几步之间选定的配置都带着。
- **服务记下每段对话在哪个配置下跑**：终端一知道自己写的是哪段对话（续接时立刻知道，新开的由 agent 的钩子报上来，在里面 `/resume` 换了一段也算），就记一笔。放在 `profiles/sessions.json`——AgentSwitch 自己的目录，**不写进 agent 的对话文件**（对话仍然和它自己的 CLI 开出来的一样）。只记不是 `Default` 的；回到 `Default` 的把那一笔删掉。每个 agent 最多留 4000 笔，旧的先丢。
- **查不到就是 `Default`**：对话是在 AgentSwitch 之外开的、从没在别的配置下跑过、或者记下的那个配置已经删了——恢复时都用这台 Mac 自己的登录，不管上次新建选的是谁。
- **更新或重启之后**再恢复的终端，同样各回各的配置（它们就是照上面的规则恢复的）。
- **设置 › Agents 里的单选去掉**：那一页只留新建、删除、代理、颜色。`POST /profiles/current` 还在（没有界面用它了）。
- **对话列表**：`GET /sessions` 给每段对话带上它的配置（不是 `Default` 时），`Resume As` 靠它标出“它自己的那个”。已结束的对话在列表里仍然不显示颜色点（§3.2：亮点说的是现在在跑的）。
- 2026-12-15（用户 #2273）：`Continue As` 续接时的模型和权限模式由服务按旧终端定：模型是选的那个（Claude Code 自己回退过就用回退之前的，见 simple-view-v0 §5.4），目标或原来的配置是按 key 付费的就不带模型（用那个配置自己的）；权限模式是它此刻的（归入三个词，比 auto 窄的按逐项确认），页面发来的模式和模型都不再算数（手机原先把跳过权限发成自动；审计 #2287：页面带了模型也不用）；不带 `switchFrom` 的普通续接仍用页面要的模型。
- 2026-12-18（用户 #3702/#3704：设置的profile里应该加一个一键将一个profile切换到另一个profile的功能，相当于批量continue as）：服务加 `POST /terminals/continue-as`，`{ harness: claude-code|codex, from, to }`。不带 `confirmed` 时只回答会换哪些（`moves`）、哪些不动及原因（`skipped`：正在干活、在等你回答、还没有会话、后台会话的查看窗口；已退出的不列）和确认文字；带 `confirmed: true` 与那份清单的 `ids` 时，逐个重新检查后经 `/terminals/resume`（`switchFrom`、`allowContextTransfer`）续接到 `to`，停旧进程前再无间隔地核对一次（检查目标出口期间开始干活或问了问题的跳过），新终端明确就绪（SessionStart、输入框或选择画面）后才删旧终端、才动下一个；新终端退出或超时就结束并移除它，旧终端（已结束）保留可再续接（审计 #3711）。每个单独回答 `ok`/`error`；已不在 `from` 下的 id 不动。同一时间只跑一批（409）。Mac：Settings › Profiles 里 Claude Code / Codex 每个配置行的「…」菜单和右键菜单有 `Continue Terminals As ›`，列同一 agent 的其他配置；选了以后面板先列会换的（Will Continue）和不动的（Stays，带原因）及服务的确认文字，`Continue` 后显示进行中（不能中途取消，服务照样做完），完了逐个列结果（汇总只说几个已切换、几个没有，原因在各行）；清单和结果都限高可滚动，每条都看得到。确认那一下的超时按台数放（30 秒 + 每台 30 秒），没收到结果就重新列一次，说还剩哪些（为空就说当前清单为空、没收到逐项结果）。只在本机：看别的节点的配置时没有这一项（节点转发不放行这条路由，一批也可能超过转发等的 120 秒；审 #3729/#3730）。一批进行中，本机终端页里开着这些旧终端的分栏原样留着，不随旧终端离开列表而收掉或清空；完了换成功的换成新终端（和单个 Continue As 一样），新终端在列表里出现前（最多 15 秒）也不收；终端列表每次请求都编号，批量结束时之前发出的都作废，比已采用的更早发出的回包也不采用，免得完成前发出的旧一轮列表晚到把它当作不存在；等待时用户已在另一栏开了新终端，就留那一栏、关掉旧的那栏；单栏时旧终端一离开列表，页面不再自动选别的终端或打开新建面板，等新终端换上，焦点留在这一栏。没换成的和没收到结果的交还平常的处理，无论怎么结束都放开。别的节点的终端页不动（id 可能相同）（审 #3728/#3731/#3736/#3738）。手机还没做
- 2026-11-14：Mac 终端右键与 iPhone 终端长按菜单加入 `Continue As`，支持 Claude Code / Codex。确认后先检查目标配置和代理，再结束旧进程、续接同一会话；原终端在新进程启动成功后移除，Mac 保留所在分栏。切换中的同一会话拒绝并发恢复。失败保留旧终端供再次恢复。手动标题按会话持久化，切换 Profile、关闭与重新恢复后保留。

### 3.4 用 sessionKey 登录配置的浏览器（2026-10-11）

用户：加一个配置填写sk的功能（claude.ai）。问过是哪一种 sk，答：sessionKey（`sk-ant-sid…`），即 claude.ai 网页自己的登录凭据。

- **做什么**：配置（不含 `Default`）可以存一个 sessionKey。服务把它作为 `claude.ai` 的 `sessionKey` Cookie 写进**这个配置自己的浏览器**，于是那个浏览器里 claude.ai 直接是已登录的；Claude Code 的 `/login` 页面开在同一个浏览器里（§5.1），只剩点一次授权。Claude Code 自己的登录仍是它自己做、自己存，AgentSwitch 不碰它的凭据。
- **不做什么**：不拿 sessionKey 去调 claude.ai 的接口，不替用户点授权，不写进 Claude Code 的任何文件，不进终端的环境。
- **保密**：同代理的密码。在 Mac 上由凭据网关封成密文（限定 `claude.ai`）再交给服务；库里只有密文，屏幕只知道“有一个”，不回显。明文只在两处短暂出现：服务向网关要值的那一下（内存里），以及浏览器自己的 Cookie 库——后者和你手动登录后留下的是同一个东西。
- **什么时候写进去**：
  - 保存时这个配置的浏览器正开着：当场写（覆盖原有的）。
  - 没开：记下“待写”，下次这个浏览器启动、开第一个标签之前写。
  - 之后每次启动：浏览器里**没有** `sessionKey` 时才补写。已经有的不动——你在那个浏览器里手动换过账号，不会被存着的旧 key 盖回去。换引擎（Chrome ↔ Camoufox）后是另一份浏览器数据，照这条规则会补上。
- **校验**：保存时向网关要一次值，形状须是 `sk-ant-sid` 开头的那种；不是就拒绝，不保存。它还有没有效服务不验（那要拿它去问 claude.ai）。
- **删除**：`Remove` 只是让服务忘掉它，浏览器里已有的登录不动（要退出就在那个浏览器里退出）。删除配置时一并删掉。
- 接口 `PUT /profiles/:agent/:id/session-key`（`{ key: 密文 | null }`，只在 Mac 上）；`GET /profiles` 里每个配置多一项 `sessionKey: true`（有的时候）。
- 界面：设置 › Agents 里配置那一行多一个 `Session Key…`，打开一张小表：一个密码框，`Save` / `Remove`。
- 没做：手机上设；Codex 等其它 agent；`sk-ant-oat…`（`claude setup-token` 的令牌）与 API key 是另外两种东西，不在这里。 API key 见 §3.6。

### 3.5 底栏标出 Claude Code 的设备标识（2026-10-11）

用户：我记得每个机器上的Claude code都有一个独特的设备id？在底栏也标注上设备id。

- **它是什么**：Claude Code 第一次运行时自己生成的一串 64 位十六进制数，记在它的 `.claude.json` 的 `userID` 里，随每个请求上报（查实 2.1.296：随机 32 字节，不取自硬件；同一个文件里另有一个 `machineID`，同样是随机生成）。它跟着目录走，所以**每个配置各有一个**（§2：新配置的 `.claude.json` 不带这一项，由它自己生成），`Default` 的就是这台 Mac 原来的那个。
- **显示**：Claude Code 终端的底栏多一项 `ID 56967b93`（前 8 位）；悬停显示完整的，点一下复制。设置 › Agents 里配置那一行悬停也能看到。
- 服务在开终端时读一次；一个从没运行过的配置那时还没有，等 Claude Code 报出会话后再读一次。只读，不写、不改。
- 没做：手机上显示；其它 agent（它们各有各的标识，没有查过）。

### 3.6 用 API key 的配置：Claude Code 与 Codex（2026-10-13）

用户：Claude和codex都加上使用apikey添加profile的方式。

- **是什么**：新建配置时多一种登录方式 `API Key`。填三样：key、`Base URL`（留空是厂商自己的地址——`https://api.anthropic.com`、`https://api.openai.com/v1`；填了就发到那里，中转与网关用这个）、`Model`（留空用 agent 自己的默认；新建终端时选了模型的以那里选的为准）。没有人要登录，所以在它名下开终端直接到提示符，不走 §3.1 的 `/login`，Claude Code 的也没有 `Session Key…`。
- **key 怎么存**：同代理密码与 session key。在 Mac 上由凭据网关封成密文再交给服务，**限定的站点就是它要发往的那个地址的站点**；库里（`profiles/profiles.json`）只有密文，任何接口都不回显，屏幕只知道地址和模型。新建、修改时服务先向网关要一次值，要不出来（不是密文、不是为这个地址封的）就不建、不存。`Base URL` 换到另一个站点时原来的密文对不上，必须一并填新的 key；同一站点内改路径、改模型不用重填。
- **key 怎么到 agent 手里**：两家都有“运行一条命令取 key”的口子，用的就是它，**key 不进 agent 的启动参数、环境变量和任何文件**：
  - Claude Code：启动那层设置里写 `apiKeyHelper`（终端自己的 hook 程序加 `key`），地址不是 Anthropic 自己的时再加 `env.ANTHROPIC_BASE_URL`。它把取到的值同时作为 `x-api-key` 与 `Authorization: Bearer` 发出。
  - Codex：启动时用 `-c` 给一个只属于这个终端的供应商（`model_provider="agentswitch"`，`model_providers.agentswitch = { name, base_url, wire_api = "responses", auth = { command, args } }`），命令同上。它作为 `Authorization: Bearer` 发出。
    - **对话记住了供应商**（2026-10-24，catop：resume codex 会话出现 `Model provider agentswitch not found`）：Codex 把对话每次用的供应商写进它的记录（0.162 起是 `thread_settings_applied` 里的 `model_provider_id`），恢复时沿用。在 key 配置下跑过的对话，记录里是 `agentswitch`；之后在不付 key 的终端里恢复（`Default`，或者"这段对话上次在哪个配置"的记录丢了，按 `Default` 开），Codex 找不到这个供应商，根本起不来。现在恢复 Codex 对话时，服务先读它最后用的供应商（从最新一页的末尾往前找，可能在几 MB 之前）：
      - 记录是 `agentswitch`、而服务没记下它上次的配置时，Codex 只有一个 key 配置就用那个；
      - 最后在不付 key 的终端里恢复（选了 `Resume As` › `Default`，或者有几个 key 配置分不出是哪个）时，用 `-c model_provider=` 告诉 Codex 用你自己的供应商：`config.toml` 顶上写的那个，没写就是 OpenAI 的，不会是 `agentswitch`。对话就此回到账号付费。
      - 实测：把出错的那段对话复制到临时的 `CODEX_HOME`，带上 `-c model_provider="openai"` 后 Codex 0.162.1 照常恢复，显示原来的对话。为了不往原对话里写东西，没有在真的 `~/.codex` 上试。
      - 这段对话上次的配置记录是怎么丢的，没有查清：服务从 10-16 起一直在运行，记录只会在同一段对话以 `Default` 启动时删掉；最可能是 10-21 有一次以 `Default` 恢复它（同样起不来），随后又 `Resume As` 回到 key 配置。审计里没有记配置，看不出来。
    - **Codex 把长对话分成几页存**（0.162，`rollout-<时间>-<对话 id>_<页 id>.jsonl`，每页从上一页结束处接着写，`session_meta` 里是同一个对话 id）：原来每一页都被当成一段对话，一段对话在列表里出现四次；按 id 找文件只认第一页（`-<id>.jsonl`），所以简略视图显示的是最早那页，删除也只删了第一页。现在同一个对话只列一次：标题取最早一页的第一个问题，其余（最后的回答、时间、模型、读哪个文件）取最新的一页；按 id 找文件时页文件也算，取最新的；删除时每一页都删。
  - 那条命令拿终端自己的 hook 令牌向本机服务要（`POST /terminals/key`，不在配对设备的名单上）；服务按终端所在的配置取出密文、向网关要值、交给它。要不到（网关没开、配置删了）命令就失败并在 stderr 说明，agent 报没有 key，不会发一个空的出去。key 换了之后，已经开着的终端下一次取就是新的；地址与模型是启动时定的，开着的终端不变。
- **各自的家目录**：
  - Claude Code：和订阅登录的配置一样有自己的目录（自己的设备标识，不沾 `Default` 的登录）。
  - Codex：**没有自己的目录，就在这台 Mac 原有的 `CODEX_HOME` 里运行**——会话、设置、对 AgentSwitch hook 的信任都是现成的、共用的，只是这个终端按 key 付费。实测那个目录自己登录着别的账号 / key 时，发出去的仍只是这个配置的 key。因此 Codex 目前**只有** API key 这一种配置；订阅登录的要另一个 `CODEX_HOME`，仍是 §12 第 4 步。没有自己目录的配置也没有自己的浏览器（用共用的那个），代理照样可以设。
- **这是不是把 key 交给了 agent**：是，和你把 key 写进它自己的设置里一样——终端不在网关后面（§8），agent 自己要发这个 key，也就能运行那条命令看到它。网关在这里管的是两件事：key 落盘时是密文；它只为那一个地址解开。
- **接口**：`POST /profiles` 多 `kind: "api"` 与 `api: { key: 密文, baseUrl?, model? }`；`PUT /profiles/:agent/:id/api`（`key` 为 null 时沿用原来的）；两者都只在本机（Mac 上是设置 › Agents；Linux 节点上是 `agentswitch profiles`，2026-10-15，见 mesh-v0 §4.3）。给了模型时，服务用解开的 key 去问那个地址自己的模型列表（Anthropic 的 `GET /v1/models`、OpenAI 的 `GET <地址>/models`），列表里没有、且明显是列表里某一个的另一种写法（`.` 写成 `-`、大小写、差两三个字符）就不存，并说最像的那个（2026-10-15，协作者把 `claude-opus-5-5` 写成了 `claude-opus-5.5`，终端开起来才发现）；与列表里任何一个都不像的照存——别名（`opus`）、带日期的名字、中转不列却能用的（2026-10-31 复审：Mac 与 iPhone 的界面不带 `force`，一律拒绝会把能用的也挡掉）；地址不给列表就不查；只在模型改了时查；`force: true`（命令行 `--force`）照存。这次询问不跟随跳转，已有配置的走它自己的代理的转发口（有代理时），见 BOUNDARY.md。`GET /profiles` 里这种配置带 `api: { baseUrl?, model? }`，每个 agent 多一项 `kinds`（能建哪几种：Claude Code 两种，Codex 只有 `api`，OpenCode 与 pi 为空）。
- **界面**（Mac，设置 › Agents）：`New Profile…` 从一个只问名字的对话框改成一张小表——名字、`Sign In With`（`Account` / `API Key`，只有一种时不出现）、选了 `API Key` 时的三栏。这种配置那一行写 `API Key · <地址的主机>`，按钮是 `API Key…`（改 key、地址、模型；key 栏留空即沿用）。iPhone 上这种配置写作 `API Key`，新建与修改仍只在 Mac。
- **查实的**（2026-10-13，Claude Code 2.1.294、Codex 0.163.0-alpha.5，`packages/daemon/scripts/api_key_probe.ts`：真的两个程序、各自一个一次性的家目录、地址是本机一个只回 401 并记下请求的替身，没有碰任何模型和账号）：Claude Code 照启动器写的设置去取 key，发到替身的是 `x-api-key` 与 `Authorization` 两个头；Codex 照启动器给的参数去取，发的是 `Authorization`，目录里另放的一个 key 没有发出去；两边的参数、环境、文件里都找不到那个 key。
- **没查实、没做的**：
  - 真的 key 对着真的接口跑一轮（没有用任何账号）；在装好的应用里点一遍新建。
  - 你的 `settings.json` 里若已经写着别家的 `ANTHROPIC_AUTH_TOKEN` / `ANTHROPIC_API_KEY`（cc switch 的写法），它和这里的 `apiKeyHelper` 谁先谁后没有测（§2 说的“要逐个盖掉”仍未做）。
  - Codex 需要认供应商的 `auth` 命令的版本（0.163 认）。ChatGPT.app 自带的那一份（0.162.0-alpha.17.2，用户的服务开 Codex 终端用的就是它）2026-10-20 补测：也认——在一次性的家目录里用 `exec` 对本机替身发一轮，替身收到的是 `auth` 命令给出的 key（`Authorization: Bearer`），0.163 同样。更早的版本没有试。
  - 续接一段在别的供应商下开始的 Codex 会话认不认，没有试。
  - 中转的地址须支持各家自己的接口（Anthropic Messages；OpenAI Responses），界面只说明、不探测。
  - 按配置分开的用量；调度任务用配置（第 6 步）。

#### 3.6.1 经中转站的 key（2026-11-29，用户 #836、#839）

**地址少写 `/v1`**
- 现象：中转站（New API 这一类）的地址填成 `https://<host>/` 时，Codex 把 `/responses` 直接接在后面，请求的是 `https://<host>/responses`。这类站点对不认识的路径一律回 200 的网页，Codex 拿到网页就失败。原来添加时的检查也把这个网页当成「地址没列模型」放过了。
- 现在问一次地址的模型（`probeModels`）时：
  - 回答是网页（`content-type: text/html`，或内容以 `<` 开头），就报「这个地址返回的是网页，不是 API」，不再当成没列模型。Claude Code（`/v1/models`）和 Antigravity（`/v1beta/models`）也一样。
  - OpenAI 风格的地址（Codex），如果没给出列表、地址路径里又没有版本号，就再问 `<地址>/v1/models`。那里有列表，就回报应该用 `<地址>/v1`（回答里的 `baseUrl`）。
- 新建、修改 key 配置时（`ApiKeys.create` / `set`）：用纠正后的地址保存；回答是网页的直接拒绝。之前已经存下的配置，下次在设置里点 `List Models` 时同样纠正一次。
- Mac 的表单：地址框直接变成带 `/v1` 的那个，旁边只写一个状态 `/v1 Added`。

**用中转站列出的模型**
- 现象：key 配置下，Codex 里报「Model 'gpt-daybreak-blue-latest' is unavailable. Use /model to see available models.」。
- 原因：这句是 Codex 自己说的（codex-rs `tui/src/chatwidget/model_command.rs`）。它的 `/model`、模型选单和 app-server 的 `model/list` 只认它自带模型目录里的名字，目录外的名字在本地就被拦下，请求根本没发出去。服务通过 app-server 切模型时（`codexTerminal.ts setModel`）也按同一份目录挡。中转站本身和 key 都没问题。
- 现在：
  - key 配置在问模型时，把地址列出的模型名记在配置上（`ProfileApi.models`）。
  - 在这个配置下开 Codex 终端，就写一份 Codex 自己格式的模型目录，用 `-c model_catalog_json=<文件>` 带上（`terminals/codexCatalog.ts`）。目录里的条目：Codex 自己认识的名字，用它自己那条；别的名字，复制它目录里的一条，只换名字。复制时保留 `model_messages` 里的说明：少了它，Codex 会拒绝整个目录、根本起不来。Codex 自己的目录在 `models_cache.json`，没有这个文件时就不带目录，和以前一样启动。
  - 新建终端的模型菜单：选了 key 配置时，列这个配置的中转模型（`GET /terminals` 的 `profileModels`），`Default` 是配置里设的那个模型。
- 2026-11-29 对 Codex 0.172 实测（本地假中转，没用真 key）：带上这份目录后，`model/list` 列出的就是中转的模型；用 `gpt-daybreak-blue-latest` 和一个 Codex 完全不认识的名字各发一轮，请求都到了中转的 `/v1/responses`，带的就是这个名字。
- 测试：daemon `tests/codexKeyRelay.test.ts`，覆盖只认 `/v1` 的中转（根路径一律回网页）、本来就带 `/v1` 的、真的不列模型的（404）、目录的生成和终端的启动参数；Mac `KeyRelayTests`。

### 3.6.2 在手机上管理配置（2026-12-02，用户 #888：在移动设备上管理配置）

iPhone（`App/Sources/Settings/ProfilesScreen.swift`）和安卓（`settings/ProfilesScreen.kt`，逐页照 iPhone）的设置里都多了 `Profiles`：
- **列表**：各家 agent 的配置一组，每行写配置名、登录的账号或 API Key、是否 Isolated、是否是新终端默认用的那个，以及上次检查的健康状态（Warning 或 Unhealthy 时标色）。
- **配置详情**：
  - Check Now 现查一次健康；Use for New Terminals 设为新终端默认；
  - 改名、改颜色；
  - key 配置可以改地址、模型，或填一个新 key。新 key 先由 Mac 用自己的 vault 密钥加密（`POST /vault/seal`），手机上不保留也不显示原文；
  - 代理（沿用原来的代理页）；
  - Add-Ons：MCP 可以开关和移除，skills 等文件可以移除，移除时确认一次；
  - 旧 Codex 配置的 Make Independent，复制项默认全勾，有终端在跑时可以先结束它们；
  - 删除，确认一次。
- **新建配置**：账号型或 API key 型都可以。账号型的登录在第一次在它名下开终端时进行。Codex 配置可以勾选从本机复制哪些内容。
- **配对设备的接口**：远端白名单新增改名（`PUT /profiles/:agent/:id/name`）、`POST /profiles/codex/:id/isolate`、`GET /profiles/addons` 和 Add-Ons 的开关、移除、复制。**安装 MCP 仍只在 Mac 上**（`POST /profiles/addons/mcp/install` 对手机回 403），因为它等于指定一个让 Mac 运行的程序，手机现在连 bypass 模式都不能开。
- **验证**：
  - daemon 的白名单测试与 Add-Ons 路由测试；
  - iPhone 与安卓的 kit 解码测试；
  - iPhone 模拟器出了两种外观的图（列表、旧 Codex 配置、key 配置）；
  - 安卓编译通过，但没出图：本机只有 API 28 的模拟器，应用要求 29 以上。

### 3.6.3 OpenCode、pi、Grok 的 key 配置（2026-12-23，用户 #4704）

用户：目前 pi、opencode 要自己写模型配置才能加一个中转 key，AgentSwitch 能不能直接加；Grok 也不能加。

- **字段**：和别的 key 配置一样是名字、地址、key、模型，另多一个 `wire`（地址说的是哪种接口）：`chat`（OpenAI Chat Completions，默认）、`responses`、`messages`（Anthropic）。只有这三家有（`WIRE_AGENTS`）；Claude Code、Codex、Antigravity 各只会一种，给了 `wire` 就忽略（HTTP）或拒绝（命令行）。改配置时不带 `wire` 是保持原来的。OpenCode、pi 没有自家地址，必须填；三家都必须有模型。
- **pi**：扩展（`piExtension.ts`）启动时 `registerProvider`，内容从这个终端的环境变量来，没有 key；key 是 `!命令`，pi 要用时自己跑。会话和设置仍是这台 Mac 自己的。
- **Grok**：写进这个配置自己 `GROK_HOME` 的 `config.toml`：`[auth_provider.agentswitch]`（取 key 的命令）和每个模型一张 `[model."…"]`。`GROK_CONFIG` 不认这些表（1.0.116 实测），所以只能写文件；每次启动只替换自己的表（表头那行有 `# AgentSwitch`，Grok 重写文件时会留着），用户在里面加的项、注释和别的表都不动；文件读不懂，在同一处写了别的，或用户自己的表用了这把 key 而 `base_url` 没写或是别的站点，就不改、不启动，并说明原因（`tomlTables.ts`）。
- **OpenCode**：写进这个终端自己的 `opencode.json` 的 `providers`。它只能从环境变量拿 key，所以由一个小脚本先问服务要 key 再 `exec` 它：**它跑的命令也读得到 key**，同 Antigravity（§6.4）。
- 三家都没改用户自己的配置文件。
- **key 只给启动时的那个站点**：配置换到别的站点后，之前开的终端再来要 key 会被拒，要重开；同一站点换 key 照常。所有 key 配置都这样。模型清单只为配置里现在这把 key 记，试一把还没保存的 key 不会改它。
- 用 key 的 OpenCode，它的服务启动失败或退出时，日志里不抄它说的话（它的环境里有 key）。
- **已知的限制**：地址不会说模型多大、会不会思考，pi 里一律按 128k 上下文、不发思考等级；这种配置下选的思考等级不起作用。Grok 启动时会另发一个小请求（模型名是它自己的 `grok-4.6`、不带 key）到这个地址，中转会拒绝，不影响对话。文字界面（`agentswitch config`）新建时一律按 `chat`，别的用 `profiles new --wire`。
- **实测**（真程序，断外网，本机假接口，一次性目录）：启动参数由 `agentLauncher` 生成，pi 1.10.0、OpenCode 2.3.2、Grok 1.0.116 × 三种接口各跑一轮，九组都拿到回复，请求带的是命令给的 key；key 不在启动参数、环境或 Grok 的文件里。**没试**：真的中转和真 key、ACP 方式、经过模型网关、OpenCode 的伴随服务。

### 3.6.4 Default 也能填地址和 key（2026-12-23，用户 #4704）

- `PUT /profiles/:agent/default/api`，字段同别的 key 配置；`{off: true}` 忘掉 key，回到这台 Mac 自己的登录。`GET /profiles` 里 `defaultKey: true` 表示这家可以。
- **只对 AgentSwitch 之后开的终端生效**，不写用户自己的配置文件，用户自己在别处开的不变。会话还在原来的目录，浏览器还是共用的那个。
- **Grok 不行**：它只从自己目录的文件里认地址（§3.6.3），Default 的目录是用户的。要用就新建配置。
- **不把用户自己的 token 发给新地址**：用户的 `~/.claude/settings.json` 里若有 `env.ANTHROPIC_AUTH_TOKEN`，Claude Code 会把它和我们的 key 一起发出去（真程序实测，本机假接口）。现在启动时把用户的 token、key、自定义头置空，地址写明。2026-11-15 以前建的、链接着用户设置的 Claude key 配置有同样的问题，一并修了；独立配置里用户自己写的仍生效。
- 保存要先问地址，中间这个配置的 key、地址或模型又被改过或被关掉，晚到的那次保存不写（409），`force` 也一样。按自己登录开着的 Default 终端，之后 Default 有了 key 也要不到。
- **模型**：Default 换了付费方式以后，继续或重启原来的终端不带旧模型，用新的那边的；恢复会话时带来的模型不在地址的清单里也不用（清单没有时照用）。限制：从 key 换回自己的登录后恢复旧会话，Claude Code、Codex、Antigravity 认不出那是中转的模型名，可能要 `/model` 换一次。

### 3.7 关掉 Claude Code 的遥测（2026-10-14）

用户：要求新profile可以选择是否关闭cc的遥测（一个环境变量）。

- **是什么**：Claude Code 的配置多一个开关 `Telemetry`，默认开（和 Claude Code 自己一样）。关掉后，在它名下开的终端里设 `DISABLE_TELEMETRY=1`——进程环境和启动那层设置的 `env` 里各写一次（用户自己设置里的 `env` 会盖过进程环境，§3.6 同理）。查实 2.1.299 认这个变量。
- **只管这一个变量**：不是 `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC`——那个连自动更新、错误上报、`/bug` 一起关，超出“遥测”；错误上报另有 `DISABLE_ERROR_REPORTING`，没有接。
- **在哪里设**：Mac 的新建配置表里一个勾选框 `Telemetry`（只有 Claude Code 的出现）；建好以后在配置那一行的右键菜单里切换，名字后面的说明写 `Telemetry Off`。改了只影响之后开的终端，开着的不变。`Default`（这台 Mac 自己的）没有这个开关，要关就照常写进你自己的设置。
- **接口**：`POST /profiles` 多一个 `telemetry: false`；`PUT /profiles/:agent/:id/telemetry` `{ on }`；只在 Mac 上，只限 Claude Code。`GET /profiles` 里关掉的配置带 `telemetry: false`。
- **没做**：iPhone 上显示与切换；其它 agent 的同类开关。

### 3.8 从 Default 复制：加上插件与状态栏，建好以后也能改（2026-11-15）

来由（用户）：像是 Claudehud 这种应该算什么？插件吗？那新建 profile 的时候能把插件也做成可选择复制的吗？；这个页面写的太蠢了，按照设计规范重新规范一下；profile 新建完成后应该也可以选择这些选项才行，加一个编辑选项。

**claude-hud 是两样东西**：一个插件（`claude-hud@claude-hud`），加上 `settings.json` 里的 `statusLine`——状态栏的命令从插件的缓存目录里找到它的程序来画。只带其中一样，状态栏不会出现。所以可复制的内容多了两类：

- **Plugins**：Default 里已装的插件，按 `名字@marketplace` 逐个勾。只列用户范围的安装（某个项目自己装的不算），且文件在 `plugins/cache/` 里、它的 marketplace 在 `plugins/known_marketplaces.json` 里有记录的。
- **Status Line**：`settings.json` 的 `statusLine` 原样复制。这台 Mac 上 claude-hud 的命令按 `${CLAUDE_CONFIG_DIR:-$HOME/.claude}` 找插件，所以到了配置自己的目录里照常能用。

**插件怎么复制**（Claude Code 2.1.325 实测）：

| 做法 | `claude plugin list` 的结果 |
| --- | --- |
| 只复制缓存目录，写 `installed_plugins.json` 与 `enabledPlugins` | `✘ failed to load — Marketplace claude-hud not found` |
| 再带上 marketplace 的目录与 `known_marketplaces.json` 里它那一条 | `✔ enabled` |

所以一个插件带过去的是：`plugins/cache/<marketplace>/<插件>/<版本>/`、`installed_plugins.json` 里它那一条（`installPath` 改成配置自己的目录）、它的 marketplace 目录与 `known_marketplaces.json` 那一条（`installLocation` 同样改写）、`settings.json` 的 `enabledPlugins`，以及 Default 在 `extraKnownMarketplaces` 里为这个 marketplace 写的来源。用新代码把 claude-hud 与 document-skills 复制进一个空目录：两个都 `✔ enabled`，状态栏的命令能画出来，复制出的记录里没有一处指回 `~/.claude`。插件的副本是配置自己的，可写（Claude Code 会就地更新它），这一点与技能的只读副本不同。插件自己存的数据（`plugins/data/`、`plugins/claude-hud/config.json` 之类）不复制。

**建好以后改**：配置那一行多一个 `Copies…`（只有自己有一份配置的 Claude Code 配置才有；与 Default 链接共用的旧配置没有）。同一张列表，按这个配置现在有的打勾：

- 新勾上的，按 Default **现在**的样子复制一份；取消勾选的，从这个配置里删掉。Default 不动。
- 服务只动请求里点名的：`PUT /profiles/claude-code/:id/copies` 收 `{ add, remove }`，`remove` 里没写的一概不碰——配置自己后来加的 MCP、自己的设置都留着。配置里有而 Default 没有的项也列出来（标 `Not in Default`），取消勾选即删除，之后不能从 Default 复制回来。
- `GET /profiles/claude-code/:id/copies` 给 `{ options, held }`，仍然只有名字。整个请求先验完再动手：`add` 里有 Default 没有的、`remove` 里有配置没有的，一样都不写。
- 对之后在它名下新开的终端生效；已开着的终端不受影响。
- 配对的设备和别的节点也能调这两个接口，与新建配置时的复制同一个范围。

**界面**（Mac，`ProfileCopyChoices`，新建与 `Copies…` 共用；预览 `-designPreviewOnly profiles` 的 `profile-copies*.png`）：一个框里每类一行，`▸ [–] Skills  2 of 8`——方框勾全部（只勾了一部分时是横线），`▸` 展开逐项勾，右边是已选数量；Default 里没有的类写 `None`、不可勾。展开的项统一左对齐、缩进一级（原先的版本里它们居中了）。`Instructions`、`Preferences`、`Status Line` 三个各是一行。短词用英文标题式大写，说明是整句中文，一处只说一遍。iPhone 上新建配置还没有这张列表。

## 4. 出口（代理）

- 出口属于身份：配置自己的身份有自己的出口；用这台 Mac 的配置，出口就是这台 Mac 的。
- 身份有上游代理时，服务为它开一个**本机转发口**（浏览器已经在用的那个转发层，browser-v0 §7.3，一个身份一个）；用这个身份的 agent 进程拿到的是 `HTTPS_PROXY` / `HTTP_PROXY = http://127.0.0.1:<口>`，`NO_PROXY=127.0.0.1,localhost`。没有上游代理的身份什么都不设，直连。
- **转发口不换**（2026-10-18）：同一个身份的代理改了、或重新保存（密码重新封成密文，密文就不一样了），转发口的端口和它自己的密码都不变，只换它后面接的代理；已经在跑的 agent 下一次请求就走新代理。原来是关掉旧转发口、在新端口开一个，已经在跑的终端拿着的还是旧端口，于是什么都连不出去（用户遇到时 Claude Code 正停在登录页）。代理被删掉时转发口照旧关掉，不改走直连。
- 这样做而不是把上游代理直接写进环境变量，有三个原因：
  - **代理的密码不进 agent 的环境**（模型能读自己的环境变量）。进程只看得到本机的口。
  - **换上游不用重开终端**，浏览器和 agent 同时换。
  - **上游可以是 SOCKS**：四家里只有 Codex 认 SOCKS 而且不完整（agents-v0 §11），转发层替它们转。你要的 HTTP 代理自然也行。
- **上游断了就是断了，不改走直连**（转发层现在对浏览器就是这样：出本机的请求一律 502）。一个本该从别处出去的账号，不会因为代理掉线而用真实地址连出去。
- **改出口立即生效**，对这个身份的浏览器和所有开着的终端都是。所以改之前界面要写明：现在有几个终端在用它。
- **管得到的范围**：agent 自己的流量四家都认（agents-v0 §11）。它跑的命令（`git`、`curl`、`npm`）和它起的 MCP 服务器继承同一组变量，认环境变量的就走出口，**不认的会直连**——环境变量是约定，不是强制。要强制得按进程拦网络，macOS 上只能套一层沙箱，而那会和 Codex、Claude Code 自己的沙箱打架，不做。
- 出口除了进程的环境，还要写进启动时叠的那层设置（§2）：你的 `settings.json` 里若有 `HTTPS_PROXY`，会把环境里的盖掉。
- Codex 的进程本身现在不带代理变量（只给它跑的命令），有出口时要给它自己也设上。
- 转发层不拆 HTTPS（只转隧道），终端里不需要装任何证书。（2026-10-16 提议，未做：简略视图要 Claude Code 的逐字时，这个转发口对 Claude Code 主进程自己去 `api.anthropic.com` 的那条连接例外——打开、原样转发、读出文字，经同一个上游；它跑的命令的连接仍只转隧道。见 simple-view-v0 §5.14。）
- `Check Exit`：经这个出口查一次对外的地址与地点（浏览器的身份已经有这一项），配置那一行和浏览器那一组都显示。
- **一处行为会变**：这台 Mac 的身份现在可以设代理，但只管浏览器；按上面的规则，之后用这台 Mac 身份的终端也会走它（§10 的 6）。

### 4.1 先查出口再开；出口写在底栏（2026-10-08）

用户（看到 `Claude Code Profiles` 里新建配置只有名字）：新建配置怎么没有写http代理的地方？
用户：还有agent新建配置的话如果设置了代理，应该再打开新配置的agent前都进行基准测试，来监测agent是否真的走代理，然后代理标注在底栏；agent对应的浏览器也是

- 配置上有 `Proxy…`：地址（`http` / `https` / `socks4` / `socks5`）、用户名、密码。密码在这台 Mac 上由凭据网关封成密文再交给服务，和浏览器身份的代理一样；屏幕上只知道“有密码”。`Default`（这台 Mac 自己的）先不设。
- 整条代理地址可以直接填进 `Server`（用户，2026-10-09，看到弹窗里三栏分开：这个代理要支持直接输入一个http代理（http 开头 带用户名密码 服务器的那种））：`http://用户名:密码@主机:端口` 粘进去，用户名和密码自己分到各自的栏里，`Server` 留下 `http://主机:端口`。不带 `http://` 的、只有 `主机:端口` 的、卖代理的常给的 `主机:端口:用户名:密码` 也认；密码里有 `@` 或写成 `%` 转义的照样读对。粘贴时当场拆；一个字一个字打的到点 `Apply & Check` 时才拆，免得字在光标下跳。拆是在这台 Mac 上做的，交给服务的仍是分开的三样、密码仍是密文。
- 设好就查一次：经这个配置的转发口、走它的代理，去问公网的出口查询（浏览器身份查出口用的那个）。查到的地址和地点记在配置上；查不到也把代理留着（可能只是暂时断了），并说出原因。
- **在这个配置名下开终端之前再查一次**，查到了才开。查不到：不开，说出原因，不退回直连。
- 查到的出口记在这个终端上，**写在底栏**配置名后面：`claude · cwork1 · Tokyo 203.0.113.9`。
- agent 进程拿到的是转发口（`HTTPS_PROXY` 等，大小写两种写法都设；`NO_PROXY` 是这台 Mac 自己），Claude Code 另在启动时叠的那层设置里也写一份，免得用户 `settings.json` 里的 `env` 盖掉。
- ~~代理服务器的主机自动加进 Clash 页的 `Go Direct`~~：2026-10-18 去掉（clash-v0 §3）。去代理的这一段照 Clash 的规则走（开着 TUN 时多半经 `Manual` 的节点）；要它直连，自己加进 `Go Direct`。

**做了的**：服务（`src/browser/exits.ts` 出口池：一个配置一个转发口，复用浏览器的转发层与出口查询；`profiles/store.ts` 存代理与上次查到的出口；`PUT /profiles/<agent>/<id>/proxy`、`POST …/check`；开终端前的检查在 `api/profiles.ts` 的 `exitFor`）、Mac（`Proxy…` 弹窗；列表右边原来写 `This Mac` 的地方改写出口；底栏）。

**真跑**（`scripts/profile_proxy_probe.ts`，拿正在运行的 Clash 的代理端口当“别处的代理”）：经转发口查到出口是新加坡的一个地址；带着终端会拿到的那组环境变量跑 `curl`，看到的是同一个地址，转发口被问了 1 次；去这台 Mac 自己的地址不经转发口；未登录的 Claude Code 2.1.294 带着同样的环境启动一次，转发口被问了 2 次——它自己的流量确实从转发口走。

**当时没做的**：配置自己的浏览器（用户：agent对应的浏览器也是）——后来做了第一版，见 §5.1。手机上不显示也不能设。带密码的代理没有用真的凭据网关走过一遍；`Proxy…` 弹窗和“查不到就不开”的提示没有在装好的应用里点过。

### 4.2 手机上也能设配置的代理（2026-10-09）

用户：“手机上没有管理代理的功能吗”“手机上也得放”（经过见 clash-v0 §9）。

- **接口**：`PUT /profiles/:agent/:id/proxy` 不再拒绝配对的设备，和 `POST /profiles/:agent/:id/check` 一起进了远程白名单（后者原来就不拒绝手机，但白名单里没有，所以实际够不着）。新建（`POST /profiles`）、删除、颜色照旧只在 Mac，手机来的回 403，也不在白名单里。
- **密码**：规矩没变——接口只收 `enc:v1:` 密文。手机上是自己封的：先向 Mac 要一次网关现在的公钥（`GET /gate/pubkey`，要不到就用配对时存下的那把），在手机上把密码封成密文，站点只有代理自己的 `host:port`，用途 `http` + `fill`，名字 `profile/proxy`——和 Mac 的 `Proxy…` 弹窗封出来的一样。明文不离开手机；已存的密码不回传，栏里显示 `Kept`，不重输就沿用（`keepPassword`）。
- **iPhone**：`Settings › Proxies` 里每个非 `Default` 的配置一行——名字前是它的颜色点，右边是它现在从哪里出去（`Tokyo 203.0.113.9`；查不到出口时是代理自己的 `host:port`；没有代理是 `This Mac`）。点进去是代理表单：上面 `Exit` 和 `Check Exit`（再查一次），下面 `Proxy` 一段 `Server`、`User Name`、`Password`、`Apply & Check`、`No Proxy`。整条 `http://用户名:密码@主机:端口`（或卖家给的 `主机:端口:用户名:密码`）粘进 `Server` 会自己拆到三栏，规则和 Mac 的一样（Kit 的 `ProxyDraft`，从 Mac 的 `BrowserProxyDraft` 搬来）。代理存下了但没查到出口时，那句话写在 `Exit` 下面。
- **已经开着的终端不换**：和 Mac 上一样，代理是开终端时给进程的，改了之后要重新开。表单底下写着。
- 代码：服务 `src/api/profiles.ts`、`src/remote/routes.ts`；Kit `API/ProxyModels.swift`（`ProxySetting`、`ProxyExit`、`ProxyDraft`、`ProxyOwner`）、`API/ProxyRoutes.swift`，`ProfileChoice` 多了 `proxy`、`exit`、`way`；应用 `Settings/ProxiesSection.swift`（`ProxyFormView`）。
- 测试：服务 `tests/profiles.test.ts`（手机设、撤、再设；明文密码照样 400）、`tests/remoteUnits.test.ts`；Kit `ProxyTests`（拆地址、`Apply` 的条件、不重输时沿用、封密文的站点 / 用途 / 名字且密文里没有明文、请求的正文）。
- 看过的：模拟器里的演示（`-uiDemoScreen proxyprofile`）。**没走过的**：真机上对着真服务和真网关设一个带密码的代理。

### 4.3 直连地址：不走代理的地方（Direct，2026-11-27）

用户 #725、#727：配置的代理之外，有些地址要走这台 Mac 自己的网络——默认是 NetBird。

- **在哪生效**：配置的转发层（`browser/forwarder.ts`，一个配置一个）。它的 Chrome 和 Camoufox 都经这个转发层出去，所以两种浏览器一样；在这个配置名下开的终端也经它出去，规则对终端同样生效。命中的请求直接连，不交给上游代理；不命中照旧走代理。这台 Mac 和局域网地址本来就直连，不用写。
- **规则**（`util/directRules.ts`）：一条一种——
  - 域名 `netbird.io`：只这个名字本身；
  - `*.` 加域名 `*.netbird.io`：它下面的所有名字，不含它本身；
  - IPv4 地址 `100.101.2.3`、IPv4 CIDR `100.64.0.0/10`：只对直接写成 IP 的地址起作用；域名不为了比对 CIDR 在本机解析（名字由代理去解析，不在本机露出）。
  - 存的时候转小写、去掉末尾的点、重复的只留一条；最多 100 条；写不对的整组拒绝。
- **默认**：没设过的配置是 `netbird.io`、`*.netbird.io`、`*.netbird.cloud`、`100.64.0.0/10`（NetBird 的服务和它分给各台机器的地址）。设成空列表就是全部走代理；`null` 回到默认。
- **存在哪**：`profiles.json` 里配置的 `direct`（没有这个字段 = 默认）。服务对外的配置列表里每个配置都带 `direct`（已经算好默认的那份）。
- **接口**：`PUT /profiles/:agent/:id/direct`，`{ rules: string[] | null }`，回配置列表。从手机也能设（和代理一样）。改完在下一个请求就生效，浏览器和终端都不用重开（转发层每两秒内最多读一次，改的时候立即作废）。
- **Mac**：Settings › Agents › 配置的 `Proxy…` 里，代理下面一栏 `Direct`：一行一条，`−` 删掉，输入框回车或 `Add` 加一条，`Reset` 回到默认。没有代理的配置也能先写好。
- **手机**：暂不做。
- **别的节点上的配置**（2026-12-08，用户 #246：给另一台节点的配置加 `*.cworkspace.tech` 只回 `not found`）：`PUT /profiles/:agent/:id/direct` 原先不在远程白名单里，配对的节点改不了。现在加进去了，和 `proxy`、`check` 并列。那台节点要是还没更新，Mac 会说“那台节点的 AgentSwitch 还不能从别的节点改直连规则……”，不再只显示 `not found`（`ProfileDirect.problem`）。
- 测过的：daemon `tests/profileDirect.test.ts`（规则的写法、匹配、命中直连 / 不命中走上游、改了立即生效、存取与接口）；Mac `ProfileProxyTests.testDirectRules`。

## 5. 浏览器

**哪个终端用哪个浏览器**：只看它的配置。配置有自己的身份，就是它自己的那个浏览器；没有，就是这台 Mac 的那个。四个 agent 一样（pi 没有浏览器工具，它只跟出口）。

**三个维度**（用户：浏览器怎么管理呢 三个维度 不同agnet、不同账号、不同项目文件夹）：

| 维度 | 决定什么 |
|---|---|
| 账号（配置） | 哪个浏览器。有自己身份的配置各一个，互相隔离：各是一个进程、一份数据、一份指纹、一个出口 |
| agent | 配置是按 agent 分的，所以**自己的浏览器从不跨 agent**。只有这台 Mac 的那个浏览器里会同时有几个 agent 的标签（今天就是这样），每个终端的 agent 只看得到、只动得了自己开的 |
| 项目文件夹 | 不决定浏览器，只是标签的名字和排序（`claude · AgentSwitch`） |

- **浏览器的个数 = 这台 Mac 的一个 + 有自己身份且在用的配置数**，和开了几个终端、几个项目无关。
- **为什么不按文件夹分**：每个项目都要把你的网站重新登一遍，而这正是共用一个浏览器要省掉的事。不分的代价只有一处：两个项目的开发服务都起在 `localhost:3000` 时，在同一个浏览器里它们是同一个站点（Cookie、本地存储、Service Worker 共用），前一个项目留下的东西会影响后一个。提议用小办法对付：标签的操作里加一个 `Clear Site Data`（清掉这个标签所在站点的数据）。
- **文件夹决定用哪个账号**（“这个仓库永远用 `Work`”）是另一回事，那是文件夹选配置，浏览器只是跟着配置走。提议以后可以给文件夹钉一个配置（没钉的跟当前配置），先不做（§10 的 12）。

**什么时候开、什么时候关**：

- 一个身份一个 Camoufox 进程（指纹是启动时给的，一个进程只能有一份）。
- **启动**：这个身份第一次被用到——agent 第一次调浏览器工具、你点右下角的图标或在 `Browser` 页它那一组里开标签、这个配置要登录。约 8 秒。
- **停止**：没有标签且闲置一阵；或你点 `Stop`。同时运行的上限先定 3 个（每个占多少内存要实测，§11）：到了上限又要开新的，就停掉最久没用且没有标签的那个；都有标签时不停任何一个，新的不启动并说明原因。
- **标签跟着谁走**：agent 的标签属于它的终端——终端删除时关掉；`Continue As` 换到另一个配置时，这个终端在旧浏览器里的标签也关掉（那边的登录态不是新账号的）。你自己的标签属于那个浏览器，不属于哪个终端或文件夹。

**标签页按 Codex 客户端的办法管**（2026-10-08 用户：不指定指纹/代理的agent默认使用 默认指纹和无代理 浏览器，指定了指纹和代理的agent使用指定指纹和代理的浏览器；不同session（包括不同agent）的浏览器标签页管理按照codex的来。上面“哪个终端用哪个浏览器”即前半句，已定；这一段是后半句，细处是提议）：

- Codex 客户端的做法（读自它内置的浏览器插件 26.1002 的说明）：浏览器是全局的，被管的是标签，按一轮对话管——agent 开的标签这一轮结束自动关；要留下必须标记，`Deliverable`（页面本身是给你的结果）或 `Handoff`（等你登录、付款、过验证码，下一轮接着做），标记只管一轮；默认在后台做，你的要求本身是“打开给我看”才调到前面；你一接手它就停。
- 搬到这里：
  - **会话各管各的标签**：每个终端（不论哪种 agent）只看得到、只动得了自己开的标签。现在就是这样。
  - **一轮结束就清**：agent 开的标签在它这一轮结束时关掉（Claude Code、Codex 的 hook 说得出一轮结束；OpenCode、pi 要看各自有没有这个信号），而不是像现在这样活到终端删除。
  - **要留下得说**：我们的 agent 用的是 Playwright 的那套工具，里面没有“标记”。提议桥多给一个工具 `browser_keep`（`deliverable` / `handoff`，可带一句原因），规则同 Codex：只管这一轮，下一轮要留再标。标了 `handoff` 的，终端在列表里显示成等你。
  - **你接手过的不关**：这一轮里你接手过的标签视同标了 `handoff`，免得你正看着它没了。
  - **默认在后台**：agent 开页面不把窗口调到前面；你点右下角的图标，或它标了 `handoff`，才调。
- 还没定：Codex 每条会话有一张“允许访问的网站”名单，要不要也搬过来（§10 的 15）；让 agent 用你自己开着的标签（Codex 的“认领”）先不做。

**`Browser` 页显示什么**：还是一张标签列表，只是先按“哪个浏览器”分组。只有这台 Mac 的那一个时，这一页和现在完全一样（不显示组头）。

```
▾ This Mac                    Direct           Running
    You                       github.com/…
    codex · AgentSwitch       localhost:8765
    claude · notes            docs.anthropic.com
▾ Claude Code · Work          http · Tokyo     Running
    You                       claude.ai/settings
    claude · AgentSwitch      localhost:8765
    claude · api-server       localhost:3000
▸ Codex · Team                socks5 · Osaka   Not Running    [ Start ]
```

- 组头一行：`This Mac`，或 `agent · 配置名`；出口；运行中 / 未启动。自己的浏览器那一组里只会有这一个配置的终端和你自己的标签。
- 组内先是你的，再是各终端的 agent，同一个文件夹的挨在一起（同 Terminals 列表的顺序）。
- 选中一个标签：右边照旧（信息、静止预览、`Show Window`、接手与交还、`Close Tab`，加一个 `Clear Site Data`）。选中组头：右边是这个身份——指纹摘要、代理、出口、`Start` / `Stop` / `Restart Browser`、`New Fingerprint`。
- 状态栏右端的身份（现在就在那里）跟着所选的那一组；`Engine` 是全机一份。
- `⌘T` 开在所选的那一组里。
- 没在运行的：记着你上次开着的那几个标签的网址，启动时恢复（agent 的标签随终端结束，不恢复）。
- 手机：同一张分组的列表，画面照旧。
- **真窗口谁是谁**：几个 Camoufox 在程序坞里长得一样。界面上不用颜色区分（ui-v0 §7：颜色只给状态和选中），提议在浏览器的工具栏里写上 `Claude Code · Work`（经配置目录里的样式表，能不能做到要实测，§11）。

**右下角的浏览器图标**：主窗口状态栏的最右端——现在那里是锁（`Encrypt & Send`），网关离开终端之后锁没有了，这个位置换成浏览器图标，跟着屏幕上的那个终端。

- 点一下：启动（如未启动）并把这个终端的浏览器叫到最前——这个终端的 agent 有标签时是它的那个窗口，没有时是你在这个浏览器里最近用的窗口，都没有就开一个空白标签。
- 这个终端的 agent 开着标签时图标是亮的，否则是暗的。
- 机器上不止一个浏览器时，图标旁写明是哪个：自己的不用另写（状态栏上已经有配置名），这台 Mac 的写 `This Mac`——只给 Claude Code 建了配置的人，在 Codex 的终端里看得到它开的不是 `Work` 的那个。
- 右键：`New Tab`、`Check Exit`、`Show in Browser Page`。
- 手机：终端页底部那一行（模式、模型、上下文）的末尾，点了跳到 `Browser` 页里它的那个标签。
- 单独开窗口的终端（dispatch-v0“单独的窗口”）状态栏里同一个位置。

**登录走对应的浏览器**（配置有自己的身份时）：agent 要开的登录页开在这个配置自己的浏览器里。办法按顺序试：给 agent 的 `BROWSER` 变量指向一个只会“在这个配置的浏览器里开标签”的小程序（Claude Code 的程序里读这个变量，四家都要实测）；不认的，服务认出屏幕上那行登录地址，在旁边给一个 `Open in Work Browser`；再不行由你把地址贴进那个浏览器。

### 5.1 配置自己的浏览器：第一版（2026-10-09）

用户：浏览器走代理的逻辑写了吗
用户：协商profile的代理用到浏览器上，然后as里登陆Claude直接打开对应的浏览器，配置里的代理加入clash直连的逻辑写了吗

（“协商”读作“把……接上”。第三问：写了，见 §4.1 与 clash-v0 §3；只有 Clash Verge 在用 AgentSwitch 的订阅时内核才有这条直连规则。）

**做法**

- **有自己代理的配置，就有自己的浏览器**；没有代理的配置和 `Default` 照旧用大家共用的那个。
- 它和共用的是同一种东西——自己的目录（`browser-profiles/<agent>.<id>`，cookie 与网站登录都在里面，与 `main` 无关）、自己的标签、自己的 agent 会话、自己的审计（`browser/of/<agent>.<id>/`）——只是**它发出去的一切都经这个配置的转发口**，也就是经这个配置的代理。agent 进程和它的浏览器从同一个地方出去。
- 第一次要用时才启动：这个配置名下的 agent 第一次用浏览器工具，或者第一次要打开一个网页。代理换了，按旧代理起的那个浏览器关掉重来；代理拿掉，它也没有了。
- **它是哪种浏览器，和共用的那个是同一个选法**：引擎里装着 Camoufox 就是 Camoufox，没有才是 Chrome。这台 Mac 上装着（156.0.1-beta.36），所以这里是 Camoufox。用 Camoufox 时每个配置的浏览器有**自己的指纹**（存在它自己的状态目录里，与共用浏览器的、与别的配置的都不同），并且**按这个配置出口所在的时区启动**（共用浏览器对它自己的代理也是这样）。
- 在 Mac 上它**有窗口**：登录要人亲手做，而 Browser 页现在只会列共用的那一个浏览器。
- **这个配置名下的 agent，浏览器工具连的是它**：agent 桥的地址后面多一段 `/profile-browser/<agent>.<id>`，服务把这一段下面的全部浏览器路由都指到这个浏览器上（共用浏览器的路由一个没动）。
- **agent 要“用系统浏览器打开”的网址——Claude Code 的 `/login` 就是这样——在它里面打开**，不落到用户自己的浏览器里（那是另一个出口）。做法：这种终端的 `PATH` 最前面放一个叫 `open` 的小程序、`BROWSER` 也指向它；它拿到一个网址就交给服务（`POST /terminals/open`，凭这个终端自己的 hook 口令），别的照旧交给系统的 `open`。服务没接（这个浏览器在这台机器上没有窗口）就报错退出，**不退回用户的浏览器**；Claude Code 这时自己会把链接写在屏幕上。
- 登录回调是 `http://localhost:<端口>/callback`：浏览器把本机地址也交给转发口，转发口对本机地址一律直连，所以回得到 Claude Code。

**出口查询不再因为查询服务拒答而算成代理不通**（真跑时撞到的：`ipinfo.io` 对很多人共用的出口回 429）。现在依次问四处（原来那一处；`ipwho.is`，也给地点和时区；Cloudflare 的 trace，给地址和国家；ipify，只给地址）；对方自己拒答（4xx）或答非所问算“代理是通的”，换下一处问；四处都这样就是“通，但不知道从哪里出去”，终端照开、底栏只写配置名。转发口或代理说不行、连不上，才算不通。

**查实的（2026-10-09）**

- Claude Code 2.1.294 在一个空的配置目录下 `claude auth login`，`PATH` 前面放一个只记账的 `open`：它被叫到了，拿到的是 `https://claude.com/cai/oauth/authorize?...&redirect_uri=http://localhost:<端口>/callback…`。登录没有做完。
- `scripts/profile_browser_probe.ts`：临时目录、代理用正在运行的 Clash 的端口。出口查询先撞 429、改问下一处得到出口。**用这台 Mac 上装的 Camoufox**（服务会选的那个；只用它的程序，不写它的目录）：页面看到的地址**和出口是同一个**；页面被告知的时区是出口的时区（查到香港时是 `Asia/Hong_Kong`；另用一个编的时区试过，也照用），浏览器自报 `Firefox/156.0`；本机的一个页面照样打得开。无窗口和有窗口各跑了一遍，结果一样。先前还用 Chrome 跑过（`PROBE_ENGINE=chrome`，没装 Camoufox 时的那条路），同样成立。
- 一处说错过：第一次实测脚本没有带上引擎，跑的是 Chrome，当时就把这台 Mac 上的浏览器说成了 Chrome。用户：不是默认都让你用camoufox吗。。——是，这台 Mac 上一直会是 Camoufox。

**没做、没验证的**

- 当时 Mac 与 iPhone 的 Browser 页都看不到配置自己的浏览器；Mac 的随后做了（§5.2）。
- 整条链在装好的应用里没有走过：在带代理的配置名下开终端、`/login`、窗口弹出来、登录完回到终端。
- 登录页认不认这个浏览器没有试过（没有真的登录）。Camoufox 是为这个准备的，但 Google 账号登录、Cloudflare 的人机验证会不会拦，要真走一遍才知道。
- Codex、OpenCode 的终端在这样的配置下怎样打开网页没有看（现在只有 Claude Code 有配置）。

### 5.2 Browser 页里看得到配置自己的浏览器（2026-10-09）

用户：把 Browser 页加上

- Mac 的 Browser 页，标签列表最上面多一小段**有哪些浏览器**：`Shared`，然后每个有自己代理的配置一行（配置名，右边是它的出口）。只有共用的那一个时这一段不出现。点哪一行，下面的标签列表、画面、接管、地址栏、底栏的身份，就都是那个浏览器的；之前在另一个浏览器里这台 Mac 接管着的标签先交还。
- 服务端：`GET /browsers` 列出它们（只在 Mac 上）。配置自己的浏览器的全部路由本来就在 `/profile-browser/<agent>.<id>/…` 下（§5.1），现在连它的身份（`/browser/identity`）也在；按地址要到一个还没造出来的，当场造出来（不启动，开第一个标签时才启动）。Mac 的客户端选了哪个浏览器，就在每个 `/browser/…` 地址前加上这一段；引擎（`/browser/engine`）是大家共用的，不加。
- 配置浏览器的代理是配置的，不在它自己的身份里：从身份框里改代理会被拒绝，并说去哪里改（Settings › Agents › 这个配置的 `Proxy…`）。指纹可以照旧在身份框里换。
- 没做的：iPhone 的 Browser 页还只有共用的那一个；在装好的应用里没有点过（画出来的是 `main-browser-profiles`）。底栏与“带到前面找对窗口”见 §5.3。

### 5.3 浏览器启动前也先查代理；登录页打开后窗口到前面；底栏写是谁的浏览器（2026-10-09）

用户：继续做

- **配置的浏览器启动之前，同样先查一次它的代理**（用户：agent对应的浏览器也是）。它是在开第一个标签时才启动的，所以查在那里：从 Browser 页往里开标签、终端里的 agent 要打开一个网址（`/login`），只要这个浏览器还没在跑，就先问代理从哪里出去；不通就不开，说“配置 X 的代理没有通，浏览器没有开：……”。已经在跑的不每开一个标签都查。
- **登录页打开后，把那个浏览器的窗口带到前面**。服务自己做不到（把一个应用放到别的应用前面是前台应用的事），所以它在给 Mac 应用的实时快照（`GET /live`，Mac 应用每 1～3 秒读一次）里带上“哪个浏览器、哪个标签、什么时候”；Mac 应用看到一条刚发生、还没处理过的，就把那个浏览器带到前面，并告诉“别让刚启动的浏览器抢到前面”的那个看守：这是人要的。给手机的快照里没有这一项。
- **同时开着几个 Camoufox**（共用的一个，配置各一个），都是同一个应用，Mac 应用靠各自启动时带的目录分辨：命令行里是 `-profile <AgentSwitch 的目录>/browser-profiles/<名字>-camoufox`（在真跑起来的 Camoufox 上看过，是这样）。Browser 页上“把窗口带到前面”因此也找得到当前选中的那个浏览器，而不是随便一个。
- **底栏**：Browser 页上选的是配置自己的浏览器时，底栏右边、身份之前写出它是谁的、从哪里出去：`cwork1 · Tokyo 203.0.113.9`。
- 查实的：命令行的样子（上一条）。实测脚本里“页面看到的地址”原来和“出口查询得到的地址”比，拿 Clash 当代理时两者会不同——Clash 按域名把不同网站从不同节点送出去；改成和“转发口自己去同一个地方时的出口”比，相同。配置自己的代理只有一个出口，没有这个问题。
- 没验证的：窗口到前面这件事只能在装好的应用里看——登录页打开到窗口到前面之间有 1～3 秒；浏览器是这一刻才启动的话，它可能先被看守送回后面、再被带到前面，闪一下。

**窗口其实没到前面：一处修正（2026-10-09，同日）。** 登录页终于开进了配置的 Camoufox 之后，用户：登陆的时候应该让浏览器蹦到前台来，在浏览器页面点击show Windows的时候也应该让对应的窗口蹦到前台来。两处都没动。查实是上面“按目录认是哪个 Camoufox”引进的错：macOS 把 Camoufox 启动的辅助程序（内容、图形、网络等进程，这台 Mac 上一个浏览器带六个）也列为“运行中的应用”，它们的程序在 Camoufox.app 里面的小应用里，启动参数里带着和浏览器同一个目录；原来的写法把它们都当成浏览器，再按目录从七个里任取一个，多半取到辅助程序，而辅助程序不能被带到前面。共用浏览器的 `Show Window` 也因此一起坏了（改之前是“取第一个”，碰巧是浏览器本身）。

- 只认浏览器本身：程序在引擎的应用里、而不在它里面的小应用里（`BrowserEngineLocation.isBrowserItself`）；按目录找时跳过带 `-parentPid` 的（辅助程序都写着它的父进程），结果确定。在这台 Mac 正在运行的进程上对过：旧判断认出 7 个，新判断只认出浏览器那 1 个。
- 登录页：服务在**启动浏览器之前**就在实时快照里说“这个浏览器的窗口有人要”（原来是标签开好之后才说，那时刚启动的浏览器已经自己到过前面、又被“还给原来的应用”了）；Mac 应用收到后一直要到它确实在最前面为止（至多 25 秒），到过一次就停——之后谁在前面是人自己的事。
- 没验证的：在装好的应用里实际看窗口跳到前面（把前台让给另一个应用只有前台应用自己能做，探针做不了）。

### 5.4 iPhone 的 Browser 页（2026-10-09）

- 配对的手机现在够得着配置自己的浏览器：`GET /browsers`，以及 `/profile-browser/:key` 下和共用浏览器一样的十三条路由（列表、开关标签、画面流、输入、导航、接管与交还、视口、填密文、本机服务、测速）。它的身份和 agent 桥不给手机。远程白名单、它的测试和 app-v0 §2 的清单都加了。
- 手机的 Browser 页，列表最上面同样是一小段浏览器：`Shared`，每个有自己代理的配置一行、右边是出口；只有共用的一个时不出现。点哪一行，列表、标签页面、新建标签、本机服务都是那个浏览器的。角标数的也是当前这个浏览器里等你的标签。
- 旧一些的 Mac 没有 `/browsers`（404）：手机就当只有共用的一个。
- 看过的：模拟器里的演示（`-uiDemoScreen browserprofiles`）——两行浏览器，选中的是 `cwork1`、右边 `Tokyo 203.0.113.9`。真机上连着真服务没有走过，也还没有装到手机上。

### 5.5 每个配置都有自己的浏览器，有没有代理都一样（2026-10-09）

用户在一个没设代理的配置下登录，登录页开在了系统默认浏览器里（用户：怎么登陆打开的不是配套的camoufox？）。查实：那个配置没有代理，而 §5.1 的第一版只给“有代理的配置”配了浏览器；那次开的终端没有拿到打开网页的小程序，配置的浏览器目录也从未建过。这条规则对多账号是错的：默认浏览器里登着哪个账号，授权页就把哪个账号给了这个配置。用户随后明确：**每个profile对应的指纹和session啥的都要隔离**。

改成：

- **`Default` 以外的每个配置都有自己的浏览器**——自己的目录（登录态、cookie、站点存储）、自己的指纹、自己的标签。有代理时经代理出去（§5.1 不变），没代理时和这台 Mac 一样直接出去。§5 开头“没指定指纹和代理的配置用 `This Mac` 的浏览器”那一条以此为准作废。
- **没代理的也走转发口**：同一个转发层，后面不接代理（`ExitPool.address(key, null)`）。这样它守的规矩和别的浏览器一样——AgentSwitch 自己的端口照样拒绝。agent 进程本身不变：没代理的配置，进程不带代理变量，照这台 Mac 的方式出去。
- **登录页开在它里面**：这个配置名下的终端拿到同一个打开网页的小程序（§5.1），`/login` 的页面开在这个配置的 Camoufox 里，窗口到前面（§5.3）。agent 的浏览器工具也用这个浏览器（一个配置一个浏览器，不分情况）。
- **只在浏览器有窗口时这样做**：没人看得见的浏览器里登不了录。服务以无窗口方式跑浏览器时（非 Mac，或关了窗口），没代理的配置不给这个小程序，照旧用系统浏览器；有代理的配置不变（宁可不开，也不从别的出口走）。
- **代理加上、换掉、拿掉**时，这个浏览器关掉重建（流量不能还走旧的路）；目录是同一个，登录态留着。
- **Browser 页**：`GET /browsers` 列出每个非 `Default` 的配置，不再只列有代理的。

**隔离到什么程度（在这台 Mac 上用真的 Camoufox 156.0.1-beta.36 量过，`packages/daemon/scripts/profile_isolation_probe.ts`，两个配置的浏览器、无窗口、临时目录）：**

- **登录态**：在 A 里登录一个站点（cookie 加站点存储），B 里同一个站点什么都没有；B 再登另一个账号，A 的还是自己的；A 关掉重开，登录还在。各在各的目录 `browser-profiles/<agent>.<id>-camoufox`，共用浏览器在 `main-camoufox`。
- **指纹**：每个配置一份，第一次用时生成、存在 `browser/of/<agent>.<id>/identity.json`、以后不变。生成的那几项里各不相同的是音频种子（每份必不同）和核心数、采样率、扬声器数（从几个值里随机取，可能碰巧一样）。
- **画面指纹（canvas）**：两个配置量出来不同——是这个版本的 Camoufox 自己加的扰动，而且同一个配置每次启动也不同（它不再接受固定的 `canvas:seed`，这个设置和 `fonts:spacing_seed` 在 beta.32 被拿掉了）。
- **没有分开的**：显卡名（`Apple M1, or similar`）、屏幕尺寸、字体与文字宽度——都是这台 Mac 真实的，每个配置一样。要让它们不同就得编造硬件，那是 §9 说的“不做”。没设代理的配置出口地址也都是这台 Mac 的。所以浏览器之间**互不相通**是做到的，**看起来像不同的机器**没有做到，也不打算做。

**登录页其实一直没被打开过：一处修正（2026-10-09，同日）。** 上面改完装上后，用户再试：登陆没成功打开camoufox。查实：终端拿到了打开网页的小程序，配置的浏览器也建了状态目录，但浏览器没启动。原因在更早的 §5.1——小程序用表单格式（`--data-urlencode`）把网址发给服务，而服务的本机监听只收 JSON 正文（`api/localGuard.ts`，防网页跨站提交表单），一律答 415；小程序于是报错退出，Claude Code 只显示“Browser didn't open?”。也就是说从 §5.1 起，`/login` 的页面在装好的服务里**从未**被打开过，有代理的配置也一样。之前没发现，是因为每一段都是对着替身验证的：单元测试把路由直接挂在没有防护的应用上，真 Claude Code 的探针对着一个什么都收的替身服务。

- 改法：小程序改发 JSON（网址里的引号、反斜杠先转义），加 `--noproxy '*'`（服务就在本机，不管终端带什么代理）；路由只读 JSON。没有去放宽监听的防护。
- 路由拒绝时在服务日志里写一行原因（不写网址）——小程序自己的报错进了 agent 的 stderr，谁也看不到，这次就是因此查了很久。
- 补了一条端到端测试：真的小程序脚本 → 和服务一样的本机监听（防护加本机口令）→ 路由 → 配置的浏览器；把小程序改回表单格式，这条测试会失败。
- **整条链用真的东西走通了**（`packages/daemon/scripts/profile_login_flow_probe.ts`，临时目录）：服务自己的开终端路由在没代理的新配置下启动真的 Claude Code → 停在登录方式选择 → 回车选第一项 → 约 2 秒后授权页开在这个配置自己的 Camoufox 里（有窗口），并记下“请把这个窗口带到前面” → 页面最后是 `claude.ai/login`，标题 `Sign in - Claude`，正常显示出邮箱、Google、Apple 几种登录方式。没有登录任何账号；Mac 应用把窗口带到前面这一步不在这个探针里。
- 探针里还看到一点：新配置的终端是带着“可以切到跳过权限”启动的，Claude Code 对没答过那条警告的目录会先停在警告上；配置的设置是链接到这台 Mac 自己那份的，所以这台 Mac 答过（`skipDangerousModePermissionPrompt`）就不会出现。

## 6. 五个 agent 各自怎么落

形状相同，各管各的，不同的只有下面这张表：

| agent | 订阅登录 | API 供应商 | 同一个 agent 的配置之间会话能共用吗 | 浏览器工具 |
|---|---|---|---|---|
| Claude Code | 另一个家目录，`/login` | 另一个家目录；地址与模型名在启动那层设置里，密钥经它自己的 `apiKeyHelper` 取 | 能（链接） | 有 |
| Codex | 另一个 `CODEX_HOME`，`codex login --device-auth`（§6.2，已做） | 不另开目录，在这台 Mac 原有的里运行；供应商用启动时的 `-c` 给（§3.6，已做） | 能：`sessions/` 整个链接过去（§6.2） | 有 |
| OpenCode | 另一套数据目录 | 不另开目录：供应商写在每个终端自己的那份配置文件里（§3.6.3，已做） | 供应商类能；订阅类不能（会话和登录在同一个目录里） | 有 |
| pi | 另一个目录 | 不另开目录：由扩展登记供应商（§3.6.3，已做） | 要实测 | 没有，只跟出口 |
| Grok | 另一个 `GROK_HOME`；在那个目录里启动，它自己开登录界面（§6.3，已做） | 自己的 `GROK_HOME`，供应商写在它的 `config.toml`（§3.6.3，已做） | 不能：会话在自己的目录里，不链接 | 没有（登录页仍开在它自己的浏览器里） |

- Codex 另有三处：服务对自己 hook 的信任记在 `CODEX_HOME` 的 `config.toml` 里，每个配置的家目录要各做一次；Daybreak 的默认值每个家目录各一份；它的后台服务也是每个家目录各一个。
- 用量那几行（各家的额度）之后按配置分开显示。

### 6.1 Codex 的订阅配置：实测（2026-10-19）

用户：（问 ChatGPT 的配置切换做了没有，答还没做、先要实测几件事后）测试一下。

Codex 0.163.0-alpha.5（服务管的那一份）；每项都在一次性的 `CODEX_HOME` 里、干净的环境下跑；模型是本机一个替身（只回一句话的 Responses 接口），没碰任何模型和账号，测完目录都删了。

- **凭据**：存文件。全新的家目录里 `codex login status` 是 `Not logged in`，所以不和这台 Mac 的登录共用钥匙串；这台 Mac 原有的登录在 `~/.codex/auth.json`（只看了它在不在）。它支持 `cli_auth_credentials_store = file | keyring | auto | ephemeral`，配置的家目录应写明 `file`，免得落进钥匙串、和别的账号混在一起。`installation_id` 各家目录各一个随机值。
- **登录开什么浏览器**：`codex login` 在 `127.0.0.1:1455` 起一个回调，不认 `BROWSER`，也不走 `PATH` 里的 `open`，直接让系统开默认浏览器（测时多开了一页，告诉了用户）。回调端口固定，两个配置不能同时这样登录；走代理的浏览器还得放过本机地址。
- **不开浏览器的登录**：`codex login --device-auth` 只打出一个固定网址 `https://auth.openai.com/codex/device` 和一次性码，不开任何东西、不要本机回调。**提议配置一律用这一种**：服务读出码，在这个配置自己的浏览器（走它的出口）里打开那一页，人在那里登录、填码。ChatGPT 那边要不要先在安全设置里开“设备码登录”，没有试（需要真账号）。
- **续接别处的会话**：
  - 按会话号在另一个家目录里续接：不行（`no rollout found for thread id`）。
  - `codex exec resume <文件路径>`：不认，悄悄开了一段新会话、没带历史。app-server 的 `thread/resume` 带 `path`：要声明 `experimentalApi`，声明了仍是同一个错误。
  - **把会话文件复制进去**：能，按会话号续接，历史完整。但之后两边各一份。
  - **链接进去**（`sessions/年/月/日/` 下放一个指向原文件的链接）：能，历史完整，新的一轮写回原文件；原来的家目录再续接，看得到这一轮。所以 Codex 也能像 Claude Code 那样“会话共用、账号分开”，做法是链接单个会话文件，而不是整个 `sessions/`（整个目录链接没有试；次日试了，也行，见 §6.2）。
  - 同一段会话不要在两个家目录里同时开着：写入锁（`thread-writer-locks/`）各家目录各一把，挡不住对方。
    - 2026-12-16（用户 #3465、#3490）：链接本机会话的配置也链接本机的 `thread-writer-locks/`（`store.ts` 的 `CODEX_LOCKS`），本机 Codex 或 ChatGPT 应用正开着的会话，配置那边再开就只能看（Codex 自己的提示：Close it there and press R to continue here），不会两边一起写。配置原来自己的锁目录里只有空的 `.lock` 文件、且没有进程开着它们（lsof，审计 #3499）时换成链接；有别的东西，或者有进程开着、lsof 问不出来，就不动，等下次开终端再看。独立的配置照旧用自己的。
      - 升级期的限制（审计 #3518）：换链接之前，这个配置下还开着的 Codex 用的仍是它自己的锁，本机和配置两边还能同时写同一段会话；`api/terminals.ts` 的 `keepLinked` 不看换没换成，终端照常开。要两边共用锁，升级后先退出这个配置下已经开着的 Codex 会话，再开。
- **不经 app-server**（用户 2026-10-19：就是别用那个codex app server就行）：配置下的 Codex 终端和今天的一样，照它的命令行原样运行（2026-10-08 起的默认，`daemon.ts` 的 `codexServer`），会话记为 `cli`。经 app-server 开的会话记为 `vscode`（app-server 自己定的，没有选项），ChatGPT App 不再把它列在项目下。登录也用命令行（`codex login --device-auth`）。服务对 hook 的信任照旧经一次 app-server 写进那个家目录的 `config.toml`，只调 `hooks/list` 与 `config/batchWrite`，不开会话。
- 还没试：别的家目录里的会话出不出现在列表里（`codex resume` 的选择页、app-server 的 `thread/list`）；ChatGPT App 的列表（它读 `~/.codex`；别的配置的会话看不到是预期的，用户只要 `Default` 同步，§7）；服务的 hook 信任与 Daybreak 默认值写进新家目录（照 `~/.codex` 的做法，没有新东西要测）。

### 6.2 Codex 的订阅配置：第一版（2026-10-20）

用户（看过 §6.1 与 hook 信任的做法）：那就照这套做吧。

**家目录**（`$AGENTSWITCH_HOME/profiles/codex/<id>/home`，在它名下的 Codex 以 `CODEX_HOME` 指向这里）：

| 放什么 | 怎么放 |
|---|---|
| 你自己的：`config.toml`、`AGENTS.md`、`AGENTS.override.md`、`skills/`、`rules/`、`prompts/`、`plugins/` | 链接到 `~/.codex` 里的同名项。这台 Mac 上没有的不造；之后有了，下一次在这个配置名下开终端前补上链接；配置自己已经有一份的不替换 |
| 会话：`sessions/`、`archived_sessions/` | 整个目录链接到 `~/.codex`（这台 Mac 上没有就先建）。补测（2026-10-20，真的 Codex 0.163、一次性目录、本机替身模型）：配置里新开的会话写进原来的目录，两边按会话号互相续接，历史完整。所以 AgentSwitch 的会话列表照旧只读 `~/.codex/sessions`，任何配置都能续接任何会话，同 Claude Code |
| 账号与设备的：`auth.json`、`installation_id`、各个库（`state_5.sqlite` 等）、缓存、锁 | 配置自己的，Codex 第一次在这里运行时自己建 |

- `config.toml` 链接过去之后，Codex 写它是顺着链接写回原文件（补测：`config/batchWrite` 之后链接还在，原文件多了那一项）。所以 hook 的信任、信任过的文件夹、`/model` 记下的模型，各配置和这台 Mac 是同一份；用户的 `config.toml` 顶层只有 `notify`、`model`、`model_reasoning_effort`、`service_tier`、`daybreak`，没有认账号的东西（只看了键名）。
- **启动**：`CODEX_HOME` 换成配置的目录，另加 `-c cli_auth_credentials_store="file"`（登录存成那个目录里的文件，不进钥匙串）和 `-c model_provider="openai"`（`config.toml` 里将来若写了别家的供应商，订阅配置也照样用 OpenAI 的）。其余与 `Default` 的 Codex 终端相同：命令行原样运行，不经 app-server（§6.1）。
- **没登录的配置从登录开始**（同 §3.1）：开终端前问 Codex 自己（`codex login status`，在那个目录里）；说没登录，终端先跑 `codex login --device-auth`，登录成功后在同一个进程里接着启动 Codex（`exec`）。配置有自己的浏览器时，登录页 `https://auth.openai.com/codex/device` 由服务开在那个浏览器里（经终端的 `BROWSER`，§5.1），从配置的出口出去；一次性码在终端屏幕上，填进那一页。登录没成功，终端结束并说明，不落到 Codex 自己的首屏——那里的 `Sign in with ChatGPT` 会开系统的浏览器（§6.1）。
- **hook 的信任按目录各查一次**：服务对每个 Codex 运行的目录各有一份检查（这台 Mac 的、每个订阅配置的），开终端前查。`config.toml` 链接着时它就是这台 Mac 的那一份，查到已信任，什么也不写。
- **谁登录着**：从目录里 `auth.json` 的身份令牌读出邮箱（只解它中间那一段，别的不读不存）。`Default` 也这样读 `~/.codex/auth.json`，所以设置里 Codex 的 `Default` 那一行现在写的是这台 Mac 上登录的 ChatGPT 账号。
- **登录放在哪、谁读得到**：`auth.json` 是 Codex 自己写的明文文件，同 `~/.codex/auth.json`。整个 `$AGENTSWITCH_HOME/profiles/` 加进了调度执行器的禁读名单（Files 栏里它因此也锁着）；终端里的 agent 读得到，和它读得到 `~/.codex/auth.json` 一样（终端只关网关与节点）。见 `packages/secret-gate/BOUNDARY.md`。
- **Mac**：新建 Codex 配置时 `Sign In With` 多了 `Account`（默认），说明换成设备码登录的那一段；配置那一节下面的说明与代理页里不再写 `/login`。手机上不能新建配置（同前），新建终端、恢复对话时照样能选它。
- **查过的**：服务的测试（目录与链接、补链接不替换、删配置不动会话、读账号、启动参数、登录在前且是同一进程、登录失败不进 Codex、`login status` 的三种回答、开终端时问的是哪个目录、hook 信任查的是哪个目录）；真的 Codex 在一次性服务里（干净环境、临时的家目录与 `$AGENTSWITCH_HOME`、没有浏览器）：建配置、开终端，屏幕是设备码登录（网址与一次性码），结束终端后没有留下进程。Mac 的新建页与配置列表看了样图。
- **没有查实的**（要真账号）：用 ChatGPT 账号真的登录一次——设备码登录可能要先在 ChatGPT 的安全设置里打开；OpenAI 的登录页在 Camoufox 里过不过得去（Claude 的在 beta.39 上过得去，真服务现在还是 beta.36）；配置的账号能用的模型与 Daybreak 和 `Default` 的不同时，新建终端里的列表仍按 `Default` 的；会话的名字（Codex 记在各目录自己的库里）和输入历史（`history.jsonl`）各配置各一份。

### 6.3 Grok 的账号配置：第一版（2026-11-26）

用户（房间里的任务）：让 Grok 支持多账号 Profile，每个 Profile 一个自己的 `GROK_HOME`，服务端加 Mac 的 Profiles 页。

- **家目录**（`$AGENTSWITCH_HOME/profiles/grok/<id>/home`，在它名下的 Grok 以 `GROK_HOME` 指过去）：Grok 的登录（`auth.json`）、设置（`config.toml`）、信任（`trusted_folders.toml`）、会话（`sessions/`）、钩子（`hooks/`）都在里面。新配置建一个空目录，**不从** `~/.grok` 复制登录，也不链接它的会话或设置；Grok 自己第一次在那个目录里运行时把其余文件建好。
- **启动**：`GROK_HOME` 换成配置的目录，其余同 `Default`（`GROK_DISABLE_AUTOUPDATER=1`、权限模式、模型与等级经 `GROK_CONFIG` 给）。AgentSwitch 的钩子文件（`hooks/agentswitch.json`）和 Chatroom Kit 的表（`config.toml` 的 `[mcp_servers.chatroom]`）写进**这次启动用的那个目录**，不再只写默认目录；在 AgentSwitch 里信任过的文件夹同样写进那个目录的 `trusted_folders.toml`——`GROK_HOME` 在写它们之前设好（`launch.ts` 的 `case "grok"`）。
- **没登录的配置不另做**：在那个目录里启动 `grok`，它自己显示登录界面（浏览器登录）；服务不问、也不传 `/login`（Grok 没有 `auth status` 这种问法）。登录页**按设计**照 §5 走它自己的浏览器（非 `Default` 的配置有一个自己的浏览器，§5.5）；Grok 认不认 `BROWSER`／`open` 小程序、登录页会不会真开在那里，没有查实。
- **谁登录着**：读那个目录 `auth.json` 顶层一项的 `email`（`grokAccount`；只读这个字段，token 不读、不存、不显示）；`Default` 读 `~/.grok/auth.json`（或 `GROK_HOME`）。
- **会话**：每个配置的会话在自己的 `sessions/` 下，不链接。会话列表把这些目录一并读（`ProfileStore.grokSessionRoots` → `SessionMonitor` 的 `grokProfileSessions`），能列、能读、能搜、能删；恢复时用这段会话上次所在的配置启动（§3.3 的同一套记录）。同一段会话在两个配置里不共用。
- **健康检查、用量**：Grok 先不做，显示 `unknown`。
- **改名**：Profiles 页的行菜单里多一项 `Rename…`（`PUT /profiles/:agent/:id/name`、`ProfileStore.rename`），从这一版起对所有 agent 的配置都可用；规则同新建（1–40 字，同一个 agent 里重名拒绝；`Default` 不改名）。只在 Mac 上。
- **没做**：API key 类（Grok 只建账号类）；`Continue As`（跨配置继续）；手机上新建与改名（照旧只在 Mac）；`elsewhere` 的检查仍只看默认目录的 `active_sessions.json`，在 AgentSwitch 之外用同一个 `GROK_HOME` 打开的会话查不出来。
- **查过的**：服务的测试（空目录、`GROK_HOME`、账号只读 `email`、钩子与工具表写进配置目录、信任写进配置目录、配置目录的会话列出/读取/删除、改名）；真的 `grok` 1.0.92 在一个新配置下启动过（一次性的 `$AGENTSWITCH_HOME`、空的 `GROK_HOME`、没有账号、没有输入任何东西）：屏幕是它的登录页（`Approve in your browser to finish signing in`），钩子文件、`config.toml` 里的 `[mcp_servers.chatroom]` 和 `trusted_folders.toml` 的那个文件夹都写进了这个配置的目录，Grok 也在那里建了自己的文件。**没有查实的**：用真账号在新配置里登录（要用户自己点）；登录页开在这个配置自己的浏览器里（探针没有浏览器服务）；在装好的应用里点一遍新建/改名/删除。

### 6.4 Antigravity 的 API key 配置：第一版（2026-11-27，聊天室 #1–#6）

用户问 agy 能不能接 API。之前答“不能”是错的：不能的是 AgentSwitch，不是程序。

**程序本身（agy 1.5.18，官方文档 + 实测，假 key、本机假接口、临时目录）：**

- 设置里 `"modelProvider": "gemini"`，环境里 `GEMINI_API_KEY`，就不登录直接用；`GOOGLE_GEMINI_BASE_URL` 指到别的 Gemini 协议接口。只设环境变量不设 `modelProvider` 没有用。
- `--settings` 里给 `modelProvider` 只对那一次启动生效，不写文件，谁也没被登出。和状态行、每次都问、deny 规则放在同一个 JSON 里都照常生效（实测：受保护文件的 `read_file` 和 `cat` 被拒，`echo` 被问，状态行报 `tool_confirmation_pending`）。
- 请求：`POST <地址>/v1beta/models/<模型>:streamGenerateContent?alt=sse`，key 在 `X-Goog-Api-Key` 头里。一句话两次请求：一个小模型起标题（`gemini-3.1-flash-lite-preview`），一个回话。中转要两个都认。
- **只接 Gemini 协议**。OpenAI、Anthropic 格式的接口不行。
- **模型名是程序自己的**：`agy models` 在这个模式下打印的是另一份清单（`gemini-4-neon-high` 这样的 id），不问接口、不看 key。`--model` 只认这些 id；发给接口的名字是 id 去掉档位（`gemini-4-neon-high` → `gemini-4-neon`）；直接给接口上的名字（`gemini-3.1-pro-preview`、中转自己起的名字）会被程序拒绝（`not recognized as a known model or custom model in settings`）。设置里的 custom model 没有查。
- 这个模式下状态行没有额度、没有账号邮箱。

**AgentSwitch 怎么落：**

- `PROFILE_KINDS.agy = ["api"]`，`API_HOME.agy = https://generativelanguage.googleapis.com`。建、改、删、换 key 都走 §3.6 的同一套路由和字段；key 存的是密文，为它要去的站点加密。
- 这种配置**没有自己的目录**：和 `Default` 用同一个 `~/.gemini`（会话、设置、MCP、信任的文件夹都是共用的），只是这一次启动换了付费方式。Add-Ons 页里它没有自己的一行。
- 开终端（`terminals/launch.ts`）：`--settings` 里加 `modelProvider: "gemini"`；地址不是 Google 自己的就给 `GOOGLE_GEMINI_BASE_URL`；模型是配置里的（开终端时另选的优先）。
- **key 在环境变量里**。程序只从 `GEMINI_API_KEY` 读，没有 helper 命令、没有文件，所以 §3.6 那句“不在任何环境里”对 agy 不成立：终端是 `sh -c 'k="$(<hook 程序> key)" || exit 1; … GEMINI_API_KEY="$k" exec agy …'`，启动那一刻向服务要（和 Claude Code、Codex 要 key 是同一条 `/terminals/key`，凭终端的 hook 令牌），要不到就不启动。key 不在服务的环境里、不在启动参数里、不落文件；但在 agy 这个进程和**它跑的每条命令**的环境里（实测：agent 跑的命令读得到）。这是程序的限制。
- **模型清单与检查**：`POST /profiles/models` 对 agy 仍然先拿 key 去问地址（key 被拒、连不上照实说），地址答了以后返回的是程序自己的 id（`listAgyKeyModels`），不是地址列的名字；建配置时模型拼错几个字符的那条检查也按这份 id。聊天室和新终端的模型菜单对 agy 的 key 配置一律用这份（Google 自己的地址也是）。
- 模型网关（model-gate-v0）：`generativelanguage.googleapis.com` 本来就在它认的主机里，配置自己的地址也会加进去；agy 在这个模式下走 `HTTPS_PROXY`（实测，假代理）。

**知道的毛病：**

- 这台 Mac 从没开过 agy（没有 `~/.gemini`）时，第一次开会先出它自己的两屏：配色、服务条款。条款里“同意收集交互数据”默认是勾着的，要自己取消。
- key 模式下它还会连 `play.googleapis.com`（设置里关了遥测也连），内容没查。
- 一个 key 配置下开的 agy 和 Default 下开的 agy 写同一个会话目录，会话列表里分不出是哪种付费方式开的（终端自己的底栏有配置名）。

**验证：**daemon `tests/agy.test.ts`（启动参数、包装脚本真的跑：有 key 进环境、没 key 不启动）、`tests/profiles.test.ts`（只能建 key 这一种、Gemini 的模型清单怎么问、模型名按程序的来）；Mac `ProfileApiKeyTests`。真程序在临时目录里对假接口跑过 `models`、`-p` 和交互界面。整条路在一个临时服务里走过一遍（`env -i`，三个临时目录，假 key 经它自己的 `/vault/seal` 封成密文）：建配置 201、`/profiles/models` 返回程序的 25 个 id、终端起来到 `idle`、发一句话假接口收到带假 key 的两次请求、屏幕上有回复、会话 id 读到；明文 key 只在 agy 进程的环境里。**没有验证**：真 key、真的官方接口或中转；经过模型网关的一整轮（临时服务里网关没开；key 模式下认不认网关的 CA 没测）；装好的应用里从头点一遍。

## 7. 官方 App 与调度

- **官方 App 不受影响**（已定）：它们用的就是 `Default` 的那一份。代价是反过来的：在别的配置下开的 Codex 会话，ChatGPT App 的会话列表里看不到（§6.1：它们在另一个家目录里）。用户（2026-10-19）：chatgpt app我只关心能不能同步我的默认配置，其他添加的账号它不能同步到chatgptapp是预期之中的事情。`Default` 就是 `~/.codex`，和 App 同一份：查过（只数了来源，没看内容），服务今天开的三个 Codex 终端的会话都在 `~/.codex` 的会话索引里，来源记为 `cli`、客户端 `codex-tui`，没有归档；App 自己开的记为 `vscode`、`Codex Desktop`。App 的列表显示不显示 `cli` 来源的，由用户在 App 里看一眼为准。Claude Code 的会话是共用的，官方那边看得到，在那边续接用的是 `Default` 的账号。
- 给 `Default` 配置开了自己的身份（§1）之后要知道：官方 App 用同一个账号仍从这台 Mac 原来的地址出去，那个账号会从两个地址出现。
- 要让官方 App 跟着换，只能像 cc switch 那样改写默认目录——订阅登录的还要换钥匙串里的条目，App 开着时两边都会坏。不做；以后若做，只对 API 供应商类的配置提供一个明确的 `Apply to This Mac`。
- **调度任务**：先不变，仍用各 agent 的 `Default` 配置与这台 Mac 的身份，全程在网关后面（§8）。之后每个 agent 的任务用它的当前配置；那时凭据网关要接在身份的出口前面（任务 → 网关 → 身份的转发口 → 上游），待设计。

## 8. 安全网关只留在调度里（已定，未做）

用户：安全网关功能可以只留在dispatch里，感觉正常session里用不到；dispatch里留着全套网关能力。

**终端里拿掉的**：

- 进程的网关环境（代理指向网关、网关的证书、`SECRET_GATE_HOME`）；Codex 给它跑的命令的那一份同样拿掉。空出来的代理位置就是 §4 的出口。
- Claude Code 终端里的网关工具（`secret_*`）。之后密文贴进终端里没有用处（没有东西替它解开）。
- 回复的加密：接口的 `seal`、Mac 的 `Encrypt & Send…`（`⌘⇧V`）与状态栏上的锁、手机回复框旁的锁与“像密码时先问”、网页控制台终端页的那一条。
- **浏览器工具前面的那一层**（已定：要浏览器工具，但不经网关）。终端里 agent 的浏览器工具直接连服务的 agent 桥：
  - 它看到的页面是原样的：快照不遮盖、截图不打码，没有 `secret_fill`。
  - 所以**登录由你来**：在那个浏览器里先登录好（登录态留在那个浏览器里），或在它的标签上接手、手打。
  - 服务自己的那几条照旧，谁来调都一样：只看得到自己的标签；只开 http(s)，AgentSwitch 自己的端口不给开；你接手时它的调用排队，接手期间的网络与控制台记录不给它；不在服务进程里执行代码。
  - 现在桥还拒绝三样：把文件写出来（截图存成文件等）、页面脚本（`browser_evaluate`）、改窗口尺寸。上传在 2026-10-11 放开了，页面脚本没有，见 §10 的 9。
  - 没有网关替模型整理工具表之后，桥要自己把它一律会拒绝的工具和参数从表里拿掉，免得模型白试。

**留着的**：

- **调度里是全套**：任务的环境、网关工具、密文替换、输入的加密、经网关的浏览器，一样不动。
- 你自己用的 `Fill Ciphertext`（`Browser` 页，往自己的标签里填密文）照旧，它不是 agent 的工具。
- 网关仍是 AgentSwitch 自己存密码的地方：代理的密码、API 供应商的密钥存成密文，明文只在服务的内存里。
- 禁区（凭据文件不给终端里的 agent 读）照旧，并且加上：一个终端读不到**别的配置**的家目录。它同终端里的其他禁区一样只挡随手的读取，不是边界（terminal-v0 §3）。
- 配置的家目录里，各家 agent 自己的凭据按它自己的方式存放（同现在的 `~/.codex/auth.json`）；AgentSwitch 自己的库与日志里只有密文或引用。

## 9. 边界：这是隔离，不是伪装

- **做的**：每个配置一套干净、自己生成的状态（标识、登录、浏览器），一个固定的出口。
- **不做**：改写 agent 上报的系统信息、冒充别的客户端或别的硬件；也不改进程的时区、主机名（那会连你自己的 `git` 提交时间一起改）。那已经不是隔离，而是对服务商造假，而且每次升级都会坏。
- **管不到的**：付款方式、邮箱与手机号、使用习惯（同样的仓库、同样的时间、提交记录里同一个名字）、同一份客户端程序的网络特征、不认环境变量的程序的直连（§4）、上面说的硬件探测若真的发出去。所以它**不保证几个账号不被关联**。
- 同时用几个账号、从别的地区使用，各家条款各有规定，由使用者自己判断。

## 10. 已定与待定

已定（2026-10-08，用户）：

1. 同一个 agent 的几个配置**共用会话记录**。
2. **身份不共用，各 agent 的配置分开**：这几个agent的profile需要分开，不能一个身份把他们全包起来。（先前选的是“可以共用，默认一对一”，讨论到“同一个人的 Claude 账号和 ChatGPT 账号共用一个身份”时改了。）
3. 官方 App **不跟着换**，不动 `~/.claude`、`~/.codex`。
4. 终端里的 agent **要浏览器工具，但不经网关**。
- 另：安全网关只留在调度里，调度里留全套。

待定（都带着提议）：

5. **各 agent 的 `Default` 起初共用这台 Mac 的那一个浏览器**（今天就是这样），提议保留：不建配置的人什么都不变，你常用的网站只登一次，不必一上来就是三四个浏览器；谁要分开，把那个 `Default` 改成自己的身份就行。另一种是连这一处也分开——每个 agent 的 `Default` 各一个浏览器。
6. 这台 Mac 的身份设了代理之后，用它的终端也跟着走（§4，提议走；现在只有浏览器走）。
7. 同时运行的浏览器上限（先 3 个，身份不共用之后更容易碰到）；几个 Camoufox 窗口怎么认（工具栏写名字，要实测）。
8. `settings.json` 在同一个 agent 的配置之间共用（提议，§2），还是拷一份各管各的。
9. 没有网关之后，终端里的浏览器工具放不放开**上传文件**和**页面脚本**。提议都先不放开，真用到再说：上传是服务替 agent 读文件，放开的话只给它自己本来读得到的（禁区之外）；页面脚本能读到你接手时手打的东西。
   > 2026-10-11 **上传放开了**（用户：“改成允许上传”；起因是终端里的 agent 想以图搜图，图传不上去）。比当初提议的“它自己读得到的”再紧一层，因为收文件的是一个网页，网页上的字也可能是在诱导它：凭据（密钥、`.env`、各种登录与令牌文件）和 AgentSwitch 自己的数据不给，文件夹不给。细则在 `docs/browser-v0.md` §5“上传”与 `packages/secret-gate/BOUNDARY.md`。调度的任务经网关，照旧不能上传。**页面脚本仍不放开。**
10. 右下角的图标放在哪：提议状态栏最右端、原来锁的位置（§5）；另一种是每个终端回复框自己的角上。
11. **你主要切的是哪一种**：几个订阅账号，还是几家 API 供应商（中转）。决定先做哪一种，以及要不要一个“从 cc switch 导入”。
12. 文件夹这一维（§5）：提议只用来整理标签；“文件夹钉一个配置”以后再加；按文件夹隔离浏览器数据不做。
15. 每个终端一张允许访问的网站名单（Codex 客户端每条会话有一张）：提议先不做，标签的清理先落地。
13. 手机上做到哪一步：提议看、选、切、`Continue As`；新建与登录先只在 Mac（§3）。
14. 一个终端里跑的命令也走出口：只能如此——子进程继承环境，除了 Codex 谁也没法单给 agent 自己设；要说清的是它不是强制的（§4）。

## 11. 动手前要查实的

都是“事实是什么”，查完才能把上面的提议变成定下来的：

1. Claude Code 在一个全新的家目录下向外发了哪些认设备的东西（尤其是硬件 UUID 有没有随默认遥测发出去）。
2. Claude Code：家目录里链接过去的目录和文件（`projects/`、`skills/`、`settings.json`）它是顺着链接写，还是把链接换成普通文件；启动那层设置能不能把你 `settings.json` 里的地址与代理盖干净。
3. Claude Code：换一个账号、换一家供应商续接同一段会话，带签名的思考内容认不认；`file-history/` 跟不跟得上。
4. Claude Code、Codex：登录页认不认 `BROWSER`；有没有不开浏览器的登录办法。（Codex：不认；有，`--device-auth`，§6.1。）
5. Codex：另一个 `CODEX_HOME` 下能不能续接别处的会话；凭据存在文件还是钥匙串、按什么区分。（已测，§6.1：链接会话文件能续接；凭据在文件里，按家目录分开。）
6. OpenCode：登录文件能不能单独指到别处（能的话订阅类也能共用会话）；pi 的会话目录。
7. Camoufox：同一份引擎同时跑几个配置目录；每个占多少内存；工具栏上写名字的办法。
8. 各家 agent 有没有不认环境变量代理的连接（更新检查、远程 MCP、WebSocket）。

**已查实（2026-10-08，Claude Code 2.1.293，没有用到任何账号）**：`CLAUDE_CONFIG_DIR` 指到一个空目录时它说 `Not logged in · Please run /login`——不会沿用这台 Mac 的登录；它在那个目录里自己生成 `.claude.json`（新的 `userID`、`machineID`）、`projects/`、`sessions/`、`backups/`。

## 12. 分步

0. §11 的查实。
1. 网关从终端里拿掉（§8）。**已做（2026-10-08）**：服务（启动环境、Claude Code 的网关工具、Codex 给命令的那份环境、回复的加密、浏览器工具直连 agent 桥并用真 Chrome 验证过）；Mac 与 iPhone 去掉了 `Encrypt & Send`、锁和“像密码时先问”的入口（里面的旧代码还在，不再打得开）。
2. Claude Code 的配置。**已做一部分（2026-10-08）**：服务（`src/profiles/store.ts`：每个配置一个家目录——你的设置与会话链接到这台 Mac 的那份，`.claude.json` 里只带不认人的部分；当前配置；`GET/POST/DELETE /profiles`；新终端按当前配置带 `CLAUDE_CONFIG_DIR` 启动）、Mac（设置 › Agents 里每个 agent 一段 Profiles：切换、新建、删除；状态栏写配置名）。真的 Claude Code 2.1.293 在这样一个目录下启动：显示未登录、不走引导、自己生成新的标识，链接仍是链接。**还没做**：真的登录一次并续接会话、新建终端面板里选配置、`Continue As`、手机上显示、API 供应商类的地址与密钥。原定：家目录、启动、登录、列表与当前配置、新建终端里选、终端上标名字、`Continue As`。只在终端里，身份都用这台 Mac 的——这一步不需要 Camoufox。
3. 配置自己的身份：每个一个转发口与一个浏览器；agent 进程的出口；状态栏的浏览器图标；`Browser` 页分组。**已做一部分（2026-10-08，§4.1；2026-10-09，§5.1）**：配置的代理、转发口、开终端前查出口、底栏标出口；配置自己的浏览器（agent 的浏览器工具与 `/login` 的页面都在里面，走同一个出口）。Mac 与 iPhone 的 Browser 页都能切到这些浏览器（§5.2、§5.4），启动前查代理、登录页窗口到前面、底栏标是谁的浏览器（§5.3）。没登录的配置开终端就从登录开始（§3.1）；配置有颜色，它名下运行的终端带同色的亮点（§3.2）。没有代理的配置也有自己的浏览器，登录页开在里面（§5.5）。配置在新建终端、恢复对话的地方选，恢复默认回到对话原来的配置（§3.3）。配置的代理手机上也能设（§4.2）。
4. Codex 的配置。**API key 这一种已做（2026-10-13，§3.6；Claude Code 的同做）**，不另开家目录；**订阅登录的已做第一版（2026-10-20，§6.2）**：另一个 `CODEX_HOME`，设备码登录，会话与设置链接共用；还没用真账号登录过。
5. OpenCode、pi。
6. 调度任务用配置。
7. （可选）`Apply to This Mac`、从 cc switch 导入、文件夹钉配置。

每一步先补演示页（`docs/design/concepts/profiles.html`），看过再做。
