# 发布前验收

## 提交前：本地门禁

私有源码不推 GitHub，托管 CI 不会运行。提交或构建候选版本前，先在源码工作区执行：

```sh
sh scripts/preflight.sh          # git diff --check、Go 测试、面板全部测试、ESLint、Go/JS 配置对照、vue-tsc、:shared:desktopTest 及 :desktop:test（须有 JDK 21）
sh scripts/preflight.sh --quick  # 跳过原生测试程序构建、额外脚本测试、vue-tsc 和 Kotlin 测试
```

`--quick` 不能替代发版前的完整回归；真正的发布验收仍按下文逐项执行。

## 源码备份

安装 `age`，在仓库外保存恢复用私钥，核对接收公钥。将外接盘或 NAS 挂到已有目录后执行
`sh scripts/backup-source-bundle.sh /Volumes/Backup "$AGE_RECIPIENT"`。
脚本校验包含所有 Git 引用及历史的 bundle，仅将加密文件放到目标目录。未提交的文件不在备份内。
定期在受控的本地目录用 `age -d -i "$IDENTITY" -o source.bundle "$BACKUP"` 解密，
执行 `git bundle verify /受控目录/source.bundle` 核对可恢复性，验证完移除解密副本。

## 每次安装 / 升级验证后：清理测试残留

验证结束且确认服务、配置和数据正常后，立即清空旧测试镜像、临时容器和升级备份，不留到下次发版再处理。检查范围包括 Docker 宿主 `192.168.3.21`（现用网关 `192.168.3.210`）、OpenWrt `192.168.3.35`、Linux 验证机 `192.168.3.23` 及本机 Docker / 本地虚拟机 / 构建缓存。

1. 清理前记录当前版本、容器及镜像 ID、服务 PID、配置摘要、挂载目录、面板健康状态与磁盘占用。核对候选路径是否被进程、容器挂载或其他工作区使用。
2. 删除已经结束测试的临时容器，再删除没有容器引用的 Open-Box 旧镜像、测试构建缓存、构建上下文和重复安装包；当前运行镜像必须保留。不按全局未使用状态直接删除其他应用的镜像、网络或数据卷。
3. 确认原配置已恢复、升级成功且无需回滚后，删除旧程序副本、`ob-verify-backup`、开发部署备份、旧内核 `.bak` 和临时测试数据。验证失败时先完成恢复并复核，再删除本次恢复材料。
4. 每次构建或发版成功后，必须彻底清除构建缓存并读回复核归零（构建脚本默认在成功结尾执行；调试需保留时传 `OPENBOX_KEEP_BUILD_CACHE=1`）：清理项目 `.build-cache`（内核源码与编译缓存、Geo 临时缓存、Go 临时缓存、`tcp-dns-hotfix` 工作区、`client-engine`/`libbox`/`native-core` 缓存）、本机系统全局 Go 编译缓存（`go clean -cache` 并检查 `du -sh "$(go env GOCACHE)"`）、`$TMPDIR`（含 macOS `/var/folders/.../T/`）下 `openbox-*` / `ob-*` 测试与构建临时目录，以及 Docker 宿主 `192.168.3.21` 全部 buildx / builder 构建缓存（`docker buildx prune -a -f && docker builder prune -a -f`，并确认 `docker buildx du` 为 `0B`）。同时保留验收结论、必要日志、本机持久化工具链（如 `~/.local/share/go`、`~/.local/share/node`）、`panel/node_modules`、源码工作区与未提交修改，不要通过强制移除 Git 工作区清理构建文件。
5. 清理后读回旧镜像 / 临时容器 / 备份清单，复核运行实例、配置摘要、PID 及面板 / 内核健康，记录实际回收空间。连接失败的环境明确记为未检查，补查完成前不得声称全部已清理。

### 本轮临时目录和清理记录

正式构建前启动受管终端，在其中完成 Geo 准备、打包、验收、发布和公开下载复核。仅本地升级验证去掉 `--release`。使用非交互流程时，可将 `"$SHELL"` 换成会按失败状态退出的验收脚本。

```sh
python3 scripts/release-verify/release_cleanup.py session --release -- "$SHELL"
```

该命令为本轮设置独立的 `TMPDIR`、`OUT`、`OPENBOX_GEO_BUNDLE_DIR` 和 `OPENBOX_RELEASE_WORKSPACE`。内核复用目录和临时候选包也放在本轮目录内。只在复核成功后以 `exit 0` 结束受管终端，失败时以 `exit 1` 退出保留现场。脚本用 `lsof` 核对占用，清理自建目录，向标准错误写入 JSON 记录。验收日志存放在本轮目录以外。只凭文件名前缀无法判定归属，其他历史目录列入未核对清单，按上面步骤检查。

路由器构建会核对本机已知缓存目录和全局 Go 编译缓存。镜像构建及 `--release` 成功退出前还会核对 Docker 上下文与每个活动构建节点均指向 `192.168.3.21`，执行两项清理并读回 `buildx du`。请先选定指向该 IP 的已核实上下文。无法核实目标、命令报错或读回未归零时退出失败，不得记录为已完成。该检查不代替各环境的服务、实例和数据复核。

## 每次发版前：检查 YouTube 教程

路由器端或客户端每次发版前，都检查[安格视界频道的最新视频](https://www.youtube.com/@Ange-Digital-Life/videos?hl=zh-CN)，不能只依赖面板的动态教程列表。

运行 `python3 scripts/release-verify/sync-youtube-readme.py --public-readme "$PUBLIC_ROOT/README.md" --check` 检查三个文件。
发现差异时去掉 `--check` 更新，复核 diff 后再跑检查。频道只列最近一批，工具保留随包历史。
可用 `--page` 离线核对已保存的频道页面，离线结果不能证明频道最新。

1. 查看频道最新上传的视频，筛选标题含 `Open-Box` 或 `openbox` 的条目（不区分大小写），核对视频链接、原标题和发布顺序。
2. 更新源码工作区及公开发布工作区 `README.md` 的「使用说明视频」，按发布先后排列、按视频 ID 去重，保留旧教程。没有新视频时不重复添加。
3. 同步源码工作区的 `panel/server/defaults/tutorial-videos.json`，使新安装及离线首次打开也有相同的教程列表；在提交和打包前完成。
4. 发布后读回 GitHub 公开分支的 README，确认新增链接已公开。若本次无法访问频道，记录「未完成检查」及原因，不将网络失败当成没有新视频。

## 每次发版前：Geo 数据及多语种说明

先比较 `MetaCubeX/meta-rules-dat` 的 `sing` 分支与随包清单；有更新时下载、校验并冻结同一提交。不要用显式缓存目录绕过检查，网络失败不能视为“没有更新”。Geo 准备及分类更新应在提交源码和构建前完成：

```sh
: "${OPENBOX_GEO_BUNDLE_DIR:?先进入上面的受管终端}"
python3 scripts/bundle-geodata.py "$OPENBOX_GEO_BUNDLE_DIR" || exit 1
export OPENBOX_GEO_MANIFEST_SHA256="$(shasum -a 256 "$OPENBOX_GEO_BUNDLE_DIR/manifest.json" | awk '{print $1}')"
node panel/scripts/gen-geo-catalog.mjs --geo-dir "$OPENBOX_GEO_BUNDLE_DIR"
python3 scripts/bundle-geodata.py "$OPENBOX_GEO_BUNDLE_DIR" --check-current
node panel/scripts/gen-geo-catalog.mjs --geo-dir "$OPENBOX_GEO_BUNDLE_DIR" --check
. scripts/singbox-tcp-dns-hotfix/versions.sh
python3 scripts/check-geodata.py "$OPENBOX_GEO_BUNDLE_DIR" panel/.tools/sing-box "$SINGBOX_UPSTREAM_VERSION"
node --test panel/scripts/geo-catalog.test.mjs
```

Node 使用 24。生成器按该快照的文件清单生成分类，不再向另一个仓库取名单；保留已校对的简体、繁体、英文说明。新分类缺少说明时停止，先补齐 `GEO_NOTES_JSON`（格式见生成器），不能仅用分类名冒充说明。`@ads`、`@cn`、`@!cn`、`@telemetry` 等子集的组合说明也要能搜索。

冻结目录须在打包缓存之外，传递绝对路径和同一清单摘要，所有平台完成后再清理。正式客户端构建会再次校验上游、分类及快照文件。显式目录缺失时中止。记录上游提交、时间、数量与变更情况。双架构路由器和本次更新的客户端均指定同一 `OPENBOX_GEO_BUNDLE_DIR`；Docker 使用对应路由器完整包。仅发布客户端也执行上面检查。路由器打包脚本会再次检查上游及分类版本。已发布版本的二进制不原地替换；Geo 更新进入下一次构建和新版本。

## 发布说明与客户端下载

仓库的 GitHub Latest 必须指向带路由器安装包、独立 `update.sh` 及校验文件的正式版，
保证已经安装的旧版入口仍能获取升级脚本。只发布客户端时使用 `gh release create ... --latest=false`，
不要覆盖路由器 Latest。路由器发布后读回 `/releases/latest` 的 tag，并实际下载
`/releases/latest/download/update.sh` 及其校验文件；客户端始终提供带版本号的下载链接。

安装脚本、升级脚本及面板检查也应核对升级脚本资产，Latest 指向客户端时从 Release feed
查找路由器正式版。测试覆盖四段客户端版本、与路由器相同格式的客户端版本、缺失或伪校验文件。

正文以本次用户可感知的改动为主，保留必要兼容提示，省略完整测试流水和内部构建细节。响应 issue 的条目标注 `#编号`，并准确限定修复范围。GitHub 正文、`release-notes.md` 和 `.sha256` 同步更新。

每次提供各平台最近正式版的实际安装包链接，尤其是本次没有客户端或仅更新部分平台时。客户端版本取安装包文件名，不能把旧客户端标成本次路由器版本；没有公开 iOS 安装包就不要编造链接。

发版流程跳过 GitHub Issues 的检查、评论和状态变更。

## 客户端内核侧源码附件

本次包含客户端安装包时，按已定的客户端内核同步规范 §8，提供与实际构建提交一致的内核侧源码；不能仅上传路由器 sing-box 源码包。以下命令只导出白名单内的已提交文件，不读取本机签名、配置、界面或桌面服务源码：

```sh
python3 scripts/package-client-kernel-source.py --commit "$CLIENT_COMMIT" --version "$CLIENT_VERSION" --kernel-source "$CLIENT_KERNEL_SOURCE" --output "$OUT"
```

将 `open-box-client-<版本>-kernel-side-source.tar.gz` 及其 `.sha256` 一起上传。解包核对 `SOURCE-MANIFEST.json` 的提交和文件摘要、包含 Android 隧道模块 / iOS 网络扩展及其 Go/Kotlin 依赖、不含 UI、独立桌面服务、私钥、签名和用户数据，再在公开下载验收中逐字节核对。

## 每次发版后：只保留最近 10 个 Release

公开下载安装验收完成后，先生成计划，再执行维护：

```sh
python3 scripts/release-verify/release-maintenance.py
python3 scripts/release-verify/release-maintenance.py --apply
```

签名前运行 `--prepare-dir`，可配合 `--notes-file <正文文件>`。将生成的 `release-notes.md` 用作 GitHub Release 正文。发布后的 `--apply` 仅校验并清理，禁止补传未签名资产或改写已签署的说明。

- 按发布时间保留最近 10 个已发布 Release，草稿不计入也不删除。
- 按安装包中的版本号定位各平台最新正式版客户端。如果仅在待删版本中，在签名前将安装包及校验文件原样复制到候选目录；核对下载前后 SHA256 和大小，版本与文件名不变。Linux 客户端仍在保留范围内但旧宿主没有签名清单或缺少对应记录时，也要在签名前原样带入候选。已有签名无效或与附件冲突时中止。
- 签名前补齐真实下载链接，发布后读回原始附件和校验文件摘要，用仓库内置公钥校验新宿主签名、清单记录、Linux 更新包及发布说明，最后删除旧 Release。缺少任何待迁移附件时停止，等下一版签名前补齐。复制、校验、链接更新失败或过程中版本清单变化时停止，不继续删除。
- 清理后读回数量和客户端下载位置；Git 标签保留。当前已有不足 10 个版本时不补造版本。

维护脚本的无网络测试：`python3 scripts/release-verify/release-maintenance.test.py`。

## 业务优选真实内核验收

业务优选变更除配置、模型和并发回归外，还运行以下隔离验收。脚本只监听回环地址，用三个本地 HTTP 代理模拟节点，不使用真实订阅、不修改路由器配置或路由表：

```sh
export OPENBOX_TEST_SINGBOX=/path/to/candidate/sing-box
node scripts/release-verify/business-preference.mjs
```

验收覆盖：拨号失败的有界备用、建连后首响应前 EOF 不重放已发送数据但影响下一条连接、目标故障不污染其他目标、实际出口与组默认节点分离，以及负载均衡在节点评分开关两种状态下仍将并发连接分散到空闲节点。业务统计应包含自动优选与负载均衡，且不泄露目标域名。三套发布验证环境运行同一脚本和同一候选内核，记录结果；模型的时间推进、候选轮换、公平试用和租约竞态由内核专项测试验证。

## 内存与吞吐基准

从对应架构的候选包取出 `bin/sing-box`，将 `OPENBOX_TEST_SINGBOX` 设为它的绝对路径。使用 Node 24 测试工具分别验证关闭和启用评分的回环吞吐。

```sh
OPENBOX_TEST_BANDWIDTH=0 node scripts/release-verify/load-balance-throughput.mjs
OPENBOX_TEST_BANDWIDTH=1 node scripts/release-verify/load-balance-throughput.mjs
```

记录同一设备、相同采样窗口内的空闲和传输 CPU、完成率、字节数、耗时及峰值内存。另测真实代理流量，区分回环、HTTP CONNECT 和 LAN TUN。面板、内核各自的历史峰值可能不同时出现。容器同时记录 cgroup 限额、用量、可回收缓存、CPU 时间和节流计数。

`bench-net/main.go` 是本地 HTTP/DNS 数据源和计数客户端，使用 Go 标准库。按 Linux 目标架构设置 `GOARCH` 为 `amd64` 或 `arm64`。

```sh
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags='-s -w' -o "$VERIFY_DIR/bench-net" scripts/release-verify/bench-net/main.go
```

历史脚本 `docker-benchmark.py` 依赖容器内 Node，`native-benchmark.py` 用旧版 Node 命令行查找面板。当前 Go 安装包不带 Node，使用这些脚本前需单独提供兼容的测试运行时并核准 Go 面板 PID。日志轮转测试只能在临时容器内运行，挂载与镜像相容的测试用 Node 24 可执行文件及依赖，覆盖默认入口。不得对现用网关运行。

```sh
docker run --rm --network none -v "$VERIFY_DIR:/verify:ro" --entrypoint /verify/node "open-box:${TAG#v}" --test /verify/docker-log-rotation.test.mjs
```

## 发布签名准备

维护者离线保管 Ed25519 私钥，使用未加密的 PKCS#8 PEM 私钥文件，存放在源码树和公开附件目录之外。只将 32 字节原始公钥的 64 位十六进制值填入 `core/engine/releaseverify/verify.go` 的 `ReleaseVerifyPublicKeyHex`。执行下列同步命令后，将公钥和两份独立脚本一并提交，再按下文锁定候选提交。

```sh
go -C core/engine run ../../scripts/sign-release-manifest.go --sync-public-key
export OPENBOX_RELEASE_SIGN_KEY_FILE='/绝对路径/离线发布私钥.pem'
go -C core/engine run ../../scripts/sign-release-manifest.go --check-key
```

缺少公钥、脚本公钥不同步、私钥缺失或不匹配都会阻止正式路由器打包。仅开发试打包可显式设置 `OPENBOX_ALLOW_DEV_VERSION=1` 且不提供私钥，使用独立产物目录。未签名的开发产物禁止发布。Linux 客户端也使用同一编译期公钥，正式打包前可用 `--check-public-key` 检查。

## 1. 锁定候选提交并打包

只在 `/Users/ange/Code/Open-Box` 的 `source/main` 上开发、验收、打包。准备好教程、Geo 及本次改动，提交并通过完整门禁。核对公开版本后设置 `TAG` 为新版本 `vX.Y.Z`，`OUT` 为缓存目录之外的空产物目录。保存 `EXPECTED_COMMIT` 贯穿构建、验收和上传，不能从待验包反推预期提交号。

```sh
test "$(git branch --show-current)" = source/main || exit 1
: "${TAG:?设置候选版本}" "${OUT:?设置产物目录}"
EXPECTED_COMMIT=$(git rev-parse HEAD)
export EXPECTED_COMMIT
OPENBOX_VERSION="$TAG" sh scripts/build-release.sh all "$OUT" || exit 1
test "$(git rev-parse HEAD)" = "$EXPECTED_COMMIT" || exit 1
```

禁止使用 `OPENBOX_ALLOW_DIRTY`、`OPENBOX_ALLOW_DEV_VERSION` 发布。逐一核对 x64、arm64 完整包及 app 组件的 `meta.json`，确认 `version`、`arch`、`sourceCommit`、`geoVersion` 和 `panelRuntime=go-static`。检查完整包内程序和面板资源属主为 `0:0`。核对独立 `install.sh`、`update.sh`、`uninstall.sh` 及各自 SHA256，独立 `update.sh` 要与完整包内文件逐字节相同。

Docker 用同批完整包和同一提交的 `docker/` 构建。脚本要求 HEAD、候选包和指定提交一致，拒绝未提交的 Docker 输入并从该提交导出构建上下文。下列步骤每个架构单独执行。默认镜像标签均为 `open-box:X.Y.Z`，切换架构前先保存对应镜像并核对归档。不要覆盖正在使用的镜像引用。

```sh
EXPECTED_COMMIT="$EXPECTED_COMMIT" sh scripts/build-docker.sh "$ARCH" "$OUT" || exit 1
# 导出 open-box-${TAG}-docker-linux-${ARCH}.tar.gz 和同名 .sha256，核对镜像架构、版本和 sourceCommit。
```

路由器打包会自动签署当前目录中的公开附件。加入 Docker、客户端、`release-notes.md` 和校验文件后，在验收前对最终附件目录再签一次。仅发客户端也按对应 Release 标签执行。`OUT` 使用绝对路径，目录中只放本次需要公开的文件。

```sh
python3 scripts/release-verify/release-maintenance.py --prepare-dir "$OUT" --tag "$TAG" || exit 1
go -C core/engine run ../../scripts/sign-release-manifest.go --version "$TAG" --dir "$OUT" || exit 1
```

一同上传 `open-box-release-manifest.json` 和 `open-box-release-manifest.json.sig`。前者包含版本、发布时间和每个附件的文件名、字节数及 SHA256，后者是覆盖完整原始 JSON 字节的 64 字节 Ed25519 分离签名。签署后不得重新排版或修改附件。公开下载后逐字节核对两份文件，确认完整包和 app 组件的 `meta.json` 都有 `releaseVerifier=ed25519-v1`。

首次迁移到签名版时，使用已从可信渠道核实的安装或升级脚本。旧脚本自身不能追溯获得验签能力。旧面板缺少验签标志时，脚本优先使用宿主 OpenSSL 3。若无可用工具且验收只使用一个本地镜像，请先在验收环境安装支持 Ed25519 的 OpenSSL 3。已启用验签的安装与升级遇到缺签、签名无效或目标版本不同会中止。

## 2. 三环境发布前验收

`192.168.3.1` 仅允许只读检查。核对 SSH 目标和端口后再启动安装验收，脚本会停止服务、备份、卸载并恢复数据。每套环境都要完成全新安装、从当前公开版升级、启动、核心功能回归，记录版本号、提交、测试项、结果与清理情况。任何一项失败都先修复并重新验收。

每轮卸载前都重新备份当前数据。还原前先确认测试内核已停止，替换后按原运行状态和自启设置复核。若 `/root/ob-verify-backup/data-etc.tar.gz` 存在，先停止验收，核对原数据、快照与实例归属，完成恢复并复核后再移走该快照。其他验收项失败但恢复已通过时，留证归档单独存入 `restored.XXXXXX/`，下轮不会复用。排障完成后按清理要求移除留证归档。

| 环境 | 目标 | 重点 |
| --- | --- | --- |
| OpenWrt | `192.168.3.35` | 面板 3036、LuCI、DNS、真实代理流量 |
| Ubuntu | `192.168.3.23` | 面板 2026、systemd、DNS、数据恢复 |
| Docker | `192.168.3.210` | 宿主 `192.168.3.21`，检查实际容器网络、挂载及升级后数据 |

Docker 宿主预加载并校验旧版及候选镜像后，执行
`TAG="$TAG" OLD_TAG="$OLD_TAG" EXPECTED_COMMIT="$EXPECTED_COMMIT" sh scripts/release-verify/verify-docker.sh > docker-check.json`。
默认仅做隔离安装、挂载升级、健康和双内核配置检查，不代表已验收 .210。
核对目标并准备恢复方案后，加 `--upgrade-existing` 才会更新实际网关。仅对无引用的专用测试标签使用 `--remove-old-test-image`。

在本机启动候选镜像。用 `--scripts` 指定同批安装脚本目录，避免读到工作区后续改动。

```sh
export TAG EXPECTED_COMMIT
python3 scripts/release-verify/fake-mirror.py --dir "$OUT" --scripts "$OUT" --tag "$TAG" --port 8765 -- "$SHELL"
```

在镜像脚本启动的子终端内设置验证机可访问的 `MIRROR`。本轮镜像验收结束后退出子终端，脚本会自动停止本次镜像并核验端口释放，随后回到外层受管终端。若镜像验收失败，在两层终端均以非零状态退出，保留恢复材料。下列主机名是假定已核实指向对应开发机的 SSH 别名。

```sh
sh scripts/release-verify/run-host.sh openbox-dev install MIRROR="$MIRROR" TAG="$TAG" EXPECTED_COMMIT="$EXPECTED_COMMIT" PORT=3036
sh scripts/release-verify/run-host.sh ubuntu23 install MIRROR="$MIRROR" TAG="$TAG" EXPECTED_COMMIT="$EXPECTED_COMMIT" PORT=2026
sh scripts/release-verify/run-host.sh openbox-dev upgrade OLD_TAG="$OLD_TAG" MIRROR="$MIRROR" TAG="$TAG" EXPECTED_COMMIT="$EXPECTED_COMMIT" PORT=3036
sh scripts/release-verify/run-host.sh ubuntu23 upgrade OLD_TAG="$OLD_TAG" MIRROR="$MIRROR" TAG="$TAG" EXPECTED_COMMIT="$EXPECTED_COMMIT" PORT=2026
```

逐项确认成功再继续。先将 `OLD_TAG` 设为上一个已发布的正式版（须早于候选版）。脚本核对实际安装版本和升级后版本。升级默认从 `https://ghfast.top` 获取旧版，可加 `OLD_MIRROR=direct` 或指定已核验的上一正式版镜像。核对旧版安装日志及实际升级起点。测试脚本取得所需脚本后才卸载，恢复材料位于 `/root/ob-verify-backup`。失败后保留恢复材料，复核原配置、数据库、面板端口和内核正常后再清理。

Docker 先用临时容器、独立网络和数据目录验证新装。再核对 `.210` 原有安装方式、配置和镜像 ID，按[Docker 升级流程](../../docker/README.md#升级)在原挂载上验证升级。校验安装后的 `meta.json`、容器健康、持久化和连通性。仅检查宿主或仅启动临时容器均不足以完成 `.210` 验收。

三套环境都要核对 CLI、纯静态 Go 面板、`/api/health`、内核启动和联网，按改动范围复测双内核、业务优选及检测策略。ARM64 另在[虚拟机](vz/README.md)中冒烟。

```sh
sh scripts/release-verify/arm64-vm.sh "$OUT/open-box-$TAG-linux-arm64.tar.gz"
```

改过升级回退逻辑时，另用隔离的故障测试包和独立镜像验证启动失败后整体回退。不得修改正式候选产物。核对日志依次记录故障版本 `BAD_TAG` 已装入、启动失败、SQLite 快照还原并读回校验、整体回退完成，原版本、提交、面板和内核均已恢复且无事务残留。下载或预检失败不能通过本项。

```sh
sh scripts/release-verify/run-host.sh openbox-dev rollback MIRROR="$BAD_MIRROR" TAG="$TAG" EXPECTED_COMMIT="$EXPECTED_COMMIT" BAD_TAG="$BAD_TAG"
```

## 3. 发布及公开下载复验

全部通过后，上传验收过的同一批产物，禁止重新构建。同步公开 README 和安装脚本。发布说明、`release-notes.md` 及 SHA256 按上文核对。检查升级弹窗和公开 README，核实所有附件下载摘要与验收批次一致。

```sh
curl -fsSL https://github.com/liandu2024/Open-Box/releases/latest/download/update.sh -o "$VERIFY_DIR/update.sh"
curl -fsSL https://github.com/liandu2024/Open-Box/releases/latest/download/update.sh.sha256 -o "$VERIFY_DIR/update.sh.sha256"
sh -n "$VERIFY_DIR/update.sh"
cmp "$OUT/update.sh" "$VERIFY_DIR/update.sh"
cmp "$OUT/update.sh.sha256" "$VERIFY_DIR/update.sh.sha256"
sh scripts/release-verify/run-host.sh openbox-dev install MIRROR=https://ghfast.top TAG="$TAG" EXPECTED_COMMIT="$EXPECTED_COMMIT" PORT=3036
sh scripts/release-verify/run-host.sh ubuntu23 install MIRROR=https://ghfast.top TAG="$TAG" EXPECTED_COMMIT="$EXPECTED_COMMIT" PORT=2026
```

还要从上一正式版的**已安装升级入口**启动一次升级，确认旧入口获取最新脚本并接力执行。完成公开下载、安装及健康复核后，再执行上文的清理与最近 10 个 Release 保留流程。

### 下载期间保持内核运行

在开发环境开启 FakeIP 和「直连不进内核」，从已安装入口（全自动探测模式）完成一次真实公开下载升级。
当 GitHub 直连可达时，脚本、版本号、组件清单、校验文件和正文下载应先使用正在运行的内核回环入口 `127.0.0.1:7891`，
将域名交给内核按现有分流规则处理；若 `7891` 代理失败则清代理裸连重试直连；若直连仍不通则自动轮询内置国内镜像
（访问内置镜像时始终清空代理变量并加 `--noproxy '*'` 直拨，绝不走 `7891`）；下载子进程的代理环境不能传给重启后的服务。

下载、校验和面板冒烟期间，原内核 PID 应保持不变。只有进入 `committing` 后才能停止内核、等待 TUN 退出，
然后停面板、替换文件并恢复原先运行的内核。另验下载失败和取消：内核 PID、原安装与 profile 均保持不变。
原本停止的内核不能因检查或下载被启动；旧脚本已暂停内核后接力到新版时，应先恢复它再联网。
本地假镜像验收不能替代这项公开 GitHub 下载检查。正式路由器只由用户手动升级，不作为自动测试目标。

直连或镜像失败只更换来源，内核代理和正在使用的 DNS 保持不变。入口尚未监听时先等待，
等待超时应安全中止并保留原服务，不能清空代理设置改走系统网络。必须复测直连/首个镜像失败、
下一个来源成功的路径，并检查 FakeIP 和「直连不进内核」配置与内核 PID 均未改变。
