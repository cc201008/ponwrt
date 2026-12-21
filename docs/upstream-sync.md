# 上游同步与分支模型

本仓库的产品分支 `pon` 只承载"官方基座 + 产品补丁"。第三方仓库只保留
**pbs05** 一条产品线：pbs05 以整段 merge 引入，其余历史来源（naoki66）已经
移除，设备表、feed 和产品包都只跟随 pbs05。这样每次同步的冲突面就只剩
"我们自己的改动"。

## 分支

| 分支 | 定义 | 规则 |
| --- | --- | --- |
| `master` | `pbs05/ponwrt` 的**纯镜像** | 本仓库是它的 GitHub fork，官方页面的 "Sync fork" 同步的就是它 —— 点了没问题。不提交任何本地改动，只允许 fast-forward |
| `pon` | 产品分支（= 官方基座 + pbs05 设备集 + 本仓库产品补丁） | 仓库默认分支，发布 tag 打在这里 |
| `topic-*` | 单用途分支（一个修复一条） | 从 `pon` 拉出，合回 `pon`；上游化的补丁在这里先成型 |

> 说明：**官方的 `immortalwrt/immortalwrt` 只通过下面的 `upstream` remote 跟踪**，
> `pon` 直接从它合并（`git merge upstream/master`）。仓库的 fork 关系挂在 pbs05 上
> （GitHub 不支持改父仓库），所以 `master` 跟随 pbs05 是预期行为，不是"主线混乱"。

远程：

```
origin     yveming/openwrt-pon                                （可写，默认分支 = pon）
upstream   immortalwrt/immortalwrt                             只读，官方基座，pon 的合并来源
pbs05      pbs05/ponwrt                                        只读，产品层（设备/镜像 profile），也是 master 的同步来源
```

`git remote set-url --push <vendor> DISABLED_READ_ONLY` 已设置，防止误推。

## 内容分层

| 层 | 内容 | 位置 | 规则 |
| --- | --- | --- | --- |
| L0 | 官方基座 | `master` | 不碰 |
| L1 | 内核/网络补丁 | `target/linux/*/patches-*`、`generic/{pending,hack}-*` | **只增不改**：上游补丁文件只读，我们的改动一律新增补丁号 |
| L2 | 产品树 | `target/linux/airoha/{dts,an7581,an7583,base-files,image,files-6.18}`、`configs/` | 新增文件零冲突；改上游文件尽量走 `files/` overlay 或 patch |
| L3 | 外置软件包 | **`openwrt-pon-feed`** + 独立上游 feed | 有独立上游 repo/feed 的包外置；pbs05 产品树自带、没有独立上游的包（如 `znxt-zn515-mt7916-eeprom`）留在主树 `package/` |
| L4 | 自留地 | `.github/`、`scripts/`、`docs/`、`CHANGELOG.md`、`feeds.conf.default`、`include/feed-patches.mk`、`patches/feeds/` | 我们自有，随产品演进 |

> 产品树自带的包不强行外置。`znxt-zn515-mt7916-eeprom` 由 pbs05 自带，
> 没有独立 repo/feed，因此保留在主树 `package/`。

## 同步流程

```sh
# 1) 看各来源的增量（只读）
scripts/sync-vendors.sh

# 2) 官方基座
git fetch upstream
git switch pon && git merge upstream/master

# 3) 产品层（必要时；新增包要移到 pon_feed，而不是留在主树）
git fetch pbs05 && git merge pbs05/master

# 4) 更新 vendor.lock 里 pbs05 的 SHA，然后构建验证
```

### 冲突裁决约定

- `target/linux/airoha/{dts,image,base-files}` 的**设备表**：以 pbs05 为准
  （包括新增的 FiberHome HG5385F-CT/USB-SFP、HG5380A/HG5580A UBI），
  额外保留本仓库自己的 FiberHome HG5582A、Nokia XG-140G-MD/TF (AN7581)、
  Nokia XG-140G-MF (AN7583)，以及上游官方新增的 Gemtek XR1710G (UBI)
  （随 `upstream/master` 进入，2026-12-10 起重新保留）。
  不要再把 naoki66 的 XG2010G UBI/2G 设备线加回来。
- `configs/*.config`：同样以 pbs05 种子为基线，但必须保留本地自定义：
  预构建 Rust 工具链开关、语音包（`kmod-an758x-*`、`asterisk-*`、
  `luci-app-voip`）、本地设备 profile，以及此前清掉的上游已删内核符号
  （`MEMCG_KMEM`/`CIFS_ACL` 等）。`FEED_video`/`pon_drivers`/`pon_userspace`
  跟随 pbs05 关闭，并显式写 `# CONFIG_FEED_pon is not set`。
- **`target/linux/**/patches-*`（L1 内核补丁栈）：以官方系列为基座，产品补丁按功能叠加，同一功能只保留一份实现。**
  直接并集不同供应商的整套补丁会出现"同号不同名""同功能两份实现"
  "补丁对当前内核已失效"等情况，`patch-kernel.sh` 失败即 `exit 1`。
  当前基准是 **pbs05/ImmortalWrt 的 bridge flowtable 官方系列 `675-01..675-14`**
  以及 pbs05 的 AN7581 WED/NPU/PON 系列（`931/932/941/947/948/951/990-01/02/
  991-996/998/999` 等，随 pbs05 合并更新）。本地 `915-01` 已随 pbs05 删除
  （pbs05 的 bridge flowtable 系列已覆盖），本地 smartrg 补丁重编号为 `990-03`。
  产品侧只保留真正需要的补丁（如 `922` 本地适配版、`925/930`、`928`/`929`、
  `9990/9993`、`9999-11`、`990-03`），以及共享驱动修复（`204`、`625/628/629`、
  `743/744/747`、`910-02`、`914/914b`）。
  官方已有同功能实现的旧副本一律删除，不叠加。每改一个补丁都要过
  `scripts/check-patch-stack.sh`。
  - `748`（USB1 HSGMII）已删除：上游 `257-02` 的 Serdes `set_mode`
    已覆盖；`999`（mt7530 trap-to-conduit）已删除：6.18.66 主线已包含。
  - `310-11`/`310-12` 暂不加入：`310-11` 与本地 `922` 重复，`310-12`
    的 `port->lock` 转换已由本地 `310-10` 覆盖。
  - `9999-12` 的 `thoff==0` 检查已由 `675-09` 吸收，不再单独保留。
  - pbs05 的新 AN7581 WED/NPU/PON 补丁是基于 pbs05 自身未刷新的补丁栈写的；
    pbs05 `22ef18f937` 直接跑 `--strict` 本身就有大量 offset/fuzz。合并后要按
    1a 节对本地 6.18.67 刷新后的基线重新生成 hunk/上下文，保持最终内核树不变。
- 纯产品开关（wireguard、i2c-tools 等）：以 `configs/*.config` 为准

## 校验

```sh
# 1) 内核补丁链是否完整、干净（2 分钟，不需要 swig/python3-setuptools）
#    - 检查 patch 结构（末尾换行、@@ 前空行）
#    - 比对 diffstat 头与正文文件段（抓 916 这类“整段 hunk 丢失”）
#    - 核对每个 @@ 是否都有 Hunk #N succeeded（抓 951 这类“静默丢 hunk”）
#    - 报告 fuzz / offset；默认只报告，加 --strict 强制 0 offset / 0 fuzz
scripts/check-patch-stack.sh airoha
scripts/check-patch-stack.sh airoha --strict   # 补丁栈清理干净后作为 CI 门禁

# 1a) 内核 bump 后的补丁刷新约定
#     strict 报 offset/fuzz 时，不要手改 hunk 行号。按构建顺序重新解包
#     linux-<ver>.tar.xz、覆盖 files/ overlay，再逐个 patch 套用，记录每个
#     文件套用前后的内容，用 git diff --no-index 重新生成补丁正文；保留
#     mail header、diffstat、`-- ` 尾注与非 git 格式补丁的文件段风格。
#     刷新后除了有意修复（见下），最终内核树应与刷新前逐字节一致。
#
#     特别注意 diffstat 与 hunk 头计数：patch(1) 只按 hunk 头声明的行数
#     读取正文，新文件 hunk 末尾多出的 `+` 行会被静默丢弃。2026-12-16
#     同步就因此发现 403 丢了 MODULE_LICENSE("GPL")、650 丢了
#     module_exit(xt_flowoffload_tg_exit)；只修正 diffstat 不够，必须同时
#     校正 @@ -0,0 +1,N @@ 的 N。

# 1b) 关键硬件功能断言（USB SerDes host mode、DTS usb0/phy、Kconfig、设备包、
#     镜像配方引用的 Build/ 命令是否仍已定义）
scripts/check-airoha-critical.sh

# 1c) 包补丁是否还能套用（内核检查覆盖不到 package/）
#     补丁只在 prepare 阶段才 apply。上游 bump 了某个包的 PKG_SOURCE_VERSION /
#     PKG_VERSION 后，补丁文件没变、被补丁的源码变了，构建会以 .rej 失败。
#     脚本按 diff 自动挑出“源码版本变了 + 带 patches/”的包，从 dl/ 解包干净
#     源码并用与 patch-kernel.sh 相同的参数回放补丁，检查 reject、hunk 计数、
#     diffstat、offset/fuzz；不依赖 build_dir（dl/ 缺归档时才回退 make prepare）。
#     加 --with-tools 可把 tools/ 纳入范围，--strict 要求 0 offset / 0 fuzz。
scripts/check-package-patches.sh 78eb1c4a 22ef18f937
scripts/check-package-patches.sh 78eb1c4a 22ef18f937 --pkg mt76 --strict --no-prepare

# 2) 种子符号是否还有效（每个种子跑一次 defconfig）
./scripts/feeds update -a && ./scripts/feeds install -a
scripts/check-seed-symbols.sh configs/an7581.config configs/an7583.config
#   或一次全部：scripts/check-seed-symbols.sh
```

`check-seed-symbols.sh` 会在 `make defconfig` 之后断言种子配置里选中的包仍然生效 ——
feed 没挂上、包被移出主树时，符号会被 Kconfig **静默丢弃**（`lucky`、`luci-app-airoha-*`
都踩过这个坑）。

## 后续可选项（未做，记录备查）

- **把 fork 关系换到 immortalwrt 上**：现在本仓库的 fork 父是 `pbs05/ponwrt`（GitHub 不支持改父仓库），
  所以 `master` 只能跟随 pbs05。若要"`master` = 官方镜像"这种更顺的逻辑，需要新建一个
  `yveming/immortalwrt` fork，把 `pon` 分支搬过去、默认分支设为 `pon`，并把 CI / secrets / releases
  迁过去；本仓库可保留为发布/文档仓库或归档。代价是一次迁移，收益是 fork 语义正确、可直接向官方提 PR。
- 本地遗留分支已清理（`legacy-master`、`legacy-master-ci`）；远端旧分支
  `kernel-fix-fraglist-gro-multicast` 也可删 —— 它的提交已在 `master`/`pon` 里（见"已知的历史坑"）。

## 已知的历史坑

- **包补丁会被“只查内核”的校验漏掉**：2026-12-16 同步时上游把 mt76 升到
  `2026-12-09~d51a5f8f`，`package/kernel/mt76/patches/0003` 的
  `mt7996/main.c` hunk 仍按旧实现写，`make` 在 prepare 阶段留下 `.rej`。
  当时 `check-patch-stack.sh --strict`、`check-airoha-critical.sh`、
  seed 检查和 `make target/linux/compile` 全绿，因为它们都不碰
  `package/`。同步时务必跑 `scripts/check-package-patches.sh <旧基线> <新提交>`。
- **mt76 条件切换 pbs05 fork**：pbs05 在 `package/kernel/mt76/Makefile`
  中按 `CONFIG_PACKAGE_airoha-en7581-mt7916-npu-firmware` 条件切到
  `https://github.com/pbs05/mt76`（`an7581-npu` 分支 `5971819b`），否则用
  `openwrt/mt76` `d51a5f8f`。`patches/` 会套到两棵源码树，`0003`/`9993`/
  `9994` 的 hunk 上下文必须两边都能套用（`0003`/`9994` 已收窄上下文，
  对 fork 只有 offset 但成功，对上游 0 offset）。`check-package-patches.sh`
  只检查 `dl/` 中的上游归档；新增或刷新 mt76 补丁后还要对 fork 干跑验证。
- **上游删镜像命令（`Build/gzip`）**：上游 `215d0527ca treewide: use
  libdeflate for gzip` 删掉了 `Build/gzip`，把设备定义改成
  `libdeflate-gzip`。我们 `target/linux/airoha/image/{an7581,an7583}.mk`
  里的本地设备块没跟着改，`make target/linux/compile` 不会暴露，直到
  `target/linux/install` 生成镜像才报 `Missing Build/gzip`。本地新增设备时
  统一用 `KERNEL := kernel-bin | libdeflate-gzip`；
  `scripts/check-airoha-critical.sh` 现在会静态检查镜像配方里引用的
  `Build/*` 是否都已定义（注意 `fit gzip ...` 是 FIT 压缩参数，不受影响）。
- **`.gitattributes` 不能对 `*.patch` 强制 LF**：本仓库曾把 `*.patch` 设为
  `text eol=lf`，结果把上游针对 CRLF 源码生成的 `tools/7z/patches/`
  （以及 `package/kernel/aic8800/patches/`）改写成 LF，`tools/7z` 在
  prepare 阶段报 `Hunk #1 FAILED ... (different line endings)`。补丁文件
  必须保持原始字节，只保留 upstream 的 `*.patch whitespace=...` 属性。
- 历史上 `image/an7581.mk` 里的 `gemtek_xr1710g*` / `gemtek_xg2010g-ubi` /
  `gemtek_xg2010g-2g-ubi` 曾被对齐 pbs05 时覆盖，后来又把 naoki66 的整套
  设备线搬回来，导致每次同步 pbs05 都在同一批设备表上冲突。2026-11-20 已
  整体移除 naoki66 这条线；2026-12-10 同步接受上游官方的 XR1710G (UBI)
  支持。合并时仍不要再把 naoki66 的 XG2010G UBI/2G profile 和 board.d
  条目加回来。
- **fraglist GRO**：`target/linux/airoha/patches-6.18/980-revert-fraglist-gro-by-default.patch`
  把 Airoha 的 fraglist GRO 改成"路由式 IPv4 组播下 opt-in"（对应上游 openwrt 的相关讨论仍在进行）。
  一旦上游（openwrt 或 kernel）接收了正式的 fraglist/GRO 修复，需要重新评估这个补丁是否还必要；
  上游 bump 内核时 `scripts/check-patch-stack.sh` 会先把冲突暴露出来 —— 提交过 PR 的那个分支
  (`kernel-fix-fraglist-gro-multicast`) 只是这个补丁的引入点，其提交已在 `master`/`pon` 里，不必保留。
- **上游删内核选项**：`immortalwrt` 会定期清理已失效的 `CONFIG_KERNEL_*`（例如 2026-11-02
  那次同步删掉 `MEMCG_KMEM`、`CIFS_ACL`、`HFS_FS_POSIX_ACL`、`HFSPLUS_FS_POSIX_ACL`、
  `NFS_ACL_SUPPORT`）以及整个 kernel 6.12 支持。种子里残留这些符号不会报错，但
  `make defconfig` 会静默丢弃 —— `scripts/check-seed-symbols.sh` 会报「符号被丢弃」，
  按提示从 `configs/*.config` 删掉即可。2026-12-21 按 pbs05 种子重写时这些旧符号
  会重新带进来，重写后必须保留本地清理并跑一次 seed 检查。
- `patches/feeds/<feed>/...` 只对 `feeds.conf.default` 里存在的 feed 生效；feed 被移除后
  目录要一起删，否则构建前会打印 "feed is not present" 并跳过。
- **`gh` 会认错仓库**：checkout 里一旦存在名为 `upstream` 的 remote（同步流程会加），
  `gh` 就认为当前仓库是 `immortalwrt/immortalwrt`（fork 语义），于是 `gh issue create` /
  `comment` / `close` 全部打到上游，报 `GraphQL: Resource not accessible by integration`。
  `check-upstream.yml` 因此在 2026-10-22 / 10-28 / 10-31 / 11-01 连续失败（token 权限一直是对的）。
  修法：job 级 `env: GH_REPO: ${{ github.repository }}`（或用 `--repo "$GITHUB_REPOSITORY"`）。
  任何新 workflow 里只要调 `gh` 又加了 `upstream` remote，都要显式钉住仓库。
- **eFuse 两套 SMC ABI**：pbs05 的 `403` + `608` 为 AN7583 PON 提供阻抗校准，
  走 DMA 整幅读（FID `0x82000001`）；上游 `230/231` 是 word-read
  （FID `0x82000005`），且到 `73bc086a` 为止没有 DT 节点，驱动不会 probe。
  两份都保留；将来迁移前必须确认 ATF 支持 word-read，并上板对比
  `pon-tx-term`/`pon-rx-impedance` 的读数。
- **补丁号 914 同号不同文件**：上游 `914-...-pcie-mediatek.c` 改的是 AN7583
  的 v1 PCIe 驱动；本地 `914/914b` 改的是 `pcie-mediatek-gen3.c` 的 EN7581
  双 HIF PERST。两者可以共存，清理补丁时不要按编号误删。
- **netdev LED 复位已上游化**：naoki66 的 `c998b5f986` 与上游
  `dd30d35ff2` 是同一功能；2026-11-25 同步时采用上游实现，删除了本地多出的
  `led_netdev_mode_reset` helper 和 `offloaded` 判断（树内没有驱动提供该
  sysfs 属性）。
- **上游 `257-02` 与本地 `910-02`**：上游 `257-02` 已用
  `REG_USB_PCIE_SEL_MASK` 实现 USB2/PCIe SerDes 端口选择；本地 `910-02`
  只保留 `en7581_clk_hw_init()` 里默认清 USB/PCIe 选择位的那一处
  （`readl`/`writel` 版本），不再自带 define。
- **583e7f0004 删掉了 916 的 clk hunk**：该提交用上游 clk 补丁替换本地 clk
  补丁时，把 `916-phy-airoha-fix-AN7583-USB-SerDes-mode-setup.patch` 里的
  `drivers/clk/clk-en7523.c` 两个 hunk 一起删了；但新的 `257-02` 并不接受
  `PHY_MODE_USB_HOST`，导致 `xhci-mtk` probe `-EINVAL`、USB 控制器不注册。
  916 是下游补丁且剩余 hunk 能干净套用，所以旧的 `check-patch-stack.sh`
  全绿。现在 `check-patch-stack.sh` 会比对 diffstat/正文，`check-airoha-critical.sh`
  会断言 SerDes host mode；同步时任何改动 `patches-*` 的 commit 都要跑这两个。
- **951 BBR3 孤立 hunk**：`951-net-tcp-bbr3-support.patch` 里 `net/ipv4/tcp.c`
  的第二个 hunk（`TCPI_OPT_ECN_LOW`）前面缺了 `--- a/` / `+++ b/` 文件头，
  `patch(1)` 会静默丢掉这个 hunk 并返回 0。现在由 hunk accounting 检查抓出。
