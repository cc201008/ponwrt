# 华为 OLT 兼容

本页记录本仓库的华为 OLT 兼容选项、默认值和现场排查方法。

## 默认行为

| 场景 | 默认 | 说明 |
| --- | --- | --- |
| EPON CTC OAM | `serial8` | 8 字节 PON SN：厂商 4 + 序列号 4，保持原行为 |
| EPON 华为兼容 | 关闭 | 只有勾选后才启用私有 OUI 和 54 字节身份块 |
| XG-PON BWM | 关闭 | 上游 `xgpon_stock_bwmap` 模块参数默认 `0`，需要时手动开启 |
| XG-PON OMCI 华为兼容 | `auto` | 检测到 OLT vendor `HWTC` 时启用 ANI-G/厂商 ME |
| OMCC 版本 | `0xb0` | 不随华为兼容自动改为 `0x86` |

## EPON OAM

### 模式一/模式二

按 54 字节上报；空位或不足的字段补 `0x00`。具体字段宽度由固件处理，用户不需要配置。

### 自定义

直接上报填写的原始字节，不按模式一/二补字段：

- `identity_block`：身份数据，十六进制。
- `auth_info`：OLT 可能读取的 10 字节附加数据，十六进制；一般留空（全零）。

### UCI

```sh
# 关闭（默认，serial8）
uci set pon.line0_oam.huawei_compat='0'
uci commit pon

# 模式一
uci set pon.line0_oam.huawei_compat='1'
uci set pon.line0_oam.identity_layout='legacy'
uci commit pon

# 模式二
uci set pon.line0_oam.huawei_compat='1'
uci set pon.line0_oam.identity_layout='huawei54'
uci set pon.line0_oam.region_code=''
uci commit pon

# 自定义
uci set pon.line0_oam.huawei_compat='1'
uci set pon.line0_oam.identity_layout='custom'
uci set pon.line0_oam.identity_block='...'
uci set pon.line0_oam.auth_info=''
uci commit pon

/etc/init.d/pon restart
```

- `huawei_compat=1` 时只应答 Huawei 私有 OUI `00:0f:3e`、`bc:61:4e`。
- 短型号 `model`、区域 `region_code` 可留空；留空补 `0x00`。
- 自定义模式不按固定格式，填什么就上报什么。

## XG-PON

### BWM

上游 `airoha-xpon` 已提供 `xgpon_stock_bwmap` 模块参数（默认 `0`，启用后仅在 XG-PON 写入 `DBG_BWM_CHK_CTRL=0x00820000`）以及 `pon_mac` 的 BWmap 诊断输出；本地驱动补丁只保留 `olt_vendor_id` sysfs 属性，供 OMCI `auto` 模式识别 OLT 厂商。

当前实测集中在 XG-PON；XGS-PON 未上板验证。需要开启时编辑 `/etc/modules.d/*airoha-xpon*`，加入：

```sh
xgpon_stock_bwmap=1
```

然后重启。查看状态：

```sh
cat /sys/module/airoha_xpon/parameters/xgpon_stock_bwmap
cat /sys/kernel/debug/airoha-xpon-pon0/mac
```

`pon_mac` 中应看到：

```
bwmap_check_control: 0x00820000
bwmap_check_status: ...
```

出现异常时把参数改回 `0` 或移除，然后重启。

### OMCI

`huawei_compat=auto/on/off`（默认 `auto`）：

- `auto`：`pond` 通过本地驱动补丁暴露的 `olt_vendor_id` sysfs 等待/轮询 OLT 厂商，检测到 `HWTC` 时启用 ANI-G/`0xfff9`/`0xffb1`；其他 OLT 或读取不到厂商时保持关闭；
- `on`：强制启用；
- `off`：保持原行为。

本地 `pon_userspace` 补丁以上游 `080cd9a`/`7f1783f` 的华为兼容实现为基线，只保留 `auto/on/off`、`wait_for_olt_vendor` 以及按需启用 ANI-G/厂商 ME 等本地增量。

```sh
uci set pon.line0_omci.huawei_compat='auto'
uci commit pon
/etc/init.d/pon restart
```

状态页会显示当前 OLT vendor 和兼容模式。

## 现场排查顺序

1. `PON 注册`：EPON `mpcp_state=registered`，XG-PON `onu_state=O5` 稳定；
2. `业务授权`：`authentication=accepted` 或 `service_ready=1`；
3. `数据面`：`data_path_configured=1`、T-CONT/GEM 已下发；
4. 最后才是 PPPoE/拨号。桥接模式下 ONU 看不到下游拨号，需要下游路由器确认。

## 已知未修

- #139 业务 GEM 下行恒 0 / TX 描述符泄漏；
- EPON MPCP/OAM MAC 双源（只有手动改 `pon0` MAC 且 OAM 先启动时触发；不改 MAC 即不受影响）。
- 驱动已合入 pbs05 的 rate-limited XG-PON RX MBI overrun 恢复与 ranging/Alloc-ID 更新，仍需上板验证。
