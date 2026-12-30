# Open-Box 版权与许可范围

除下文明确列出的授权外，Open-Box 自有程序按闭源专有软件分发，适用 [LICENSE](LICENSE)。公开仓库用于提供官方发行版、部署脚本、文档和问题反馈；公开可下载不代表自有实现获得开源授权。

未经许可，禁止复制传播自有代码、再分发或销售自有程序、制作换名或重新打包的衍生产品、反编译、反汇编、逆向恢复自有实现及绕过授权。允许用户在自己的设备上正常安装、离线使用、升级、备份和恢复；适用法律不可排除的权利不受限制。

## 第三方组件与既有许可

- 面板前端以 AnGe-ClashBoard / zashboard 为基础。zashboard 的原始代码保留 MIT 许可，原始版权及许可全文随包保留为 `panel/server/resources/licenses/panel.LICENSE`。Open-Box 的声明不限制 MIT 已授予的权利。
- sing-box 内核保留其 GPL 许可，随包提供 `bin/sing-box.LICENSE`，每个官方 Release 同时提供对应的内核源码、补丁及构建资料附件。该内核的使用、修改、复制及再分发权利按其原许可处理。
- 路由器随包提供的 [mihomo](https://github.com/MetaCubeX/mihomo) 由 MetaCubeX 和上游贡献者享有相应版权，保留 GPL-3.0 许可及原有版权声明。安装目录中的 `bin/mihomo.LICENSE` 和 `bin/mihomo.SOURCE.txt` 记录许可与来源。对应版本 [Release](https://github.com/liandu2024/Open-Box/releases) 的 `mihomo-<版本>-source.tar.gz` 提供应用补丁后的内核源码与构建资料。
- `core/engine` 为 Open-Box 原创模块。随客户端静态链接至 libbox / sing-box 内核或移动端隧道进程时，该模块按 GPL-3.0-or-later 授权，完整对应源码随该版本 Release 的客户端内核源码附件和同版本内核源码包提供。独立运行的界面与桌面辅助服务不属于该源码附件。
- Node.js、Go 运行时、Go 模块、面板依赖、规则数据库及 Docker 基础镜像中的其他第三方组件按各自许可证授权。随组件保留原始许可证及版权声明。
- `panel/server/resources/licenses/open-box.LICENSE` 和 `open-box.COPYRIGHT.md` 是自有程序的许可及本说明副本，程序组件升级也保留这些文件。

本次声明随 v0.1.321 起的发行版提供，只覆盖 Open-Box 权利人有权许可的自有部分，不把第三方组件改为闭源，也不追溯撤销任何旧版本或其他材料已经授予的许可。涉及旧版本的版权争议，应核对相应文件的来源、发布时许可和具体复制内容。

## 官方来源

官方仓库及发行版：[liandu2024/Open-Box](https://github.com/liandu2024/Open-Box)。转载文档或使用公开脚本不构成获得自有程序源码、品牌或衍生发行授权。
