# TB710FU Power V2 稳定候选基线记录

- **Git Commit**: `f297e6b` (Tag: `v2.0.1-s2idle-baseline`)
- **记录时间**: 2026-12-15 03:16

## 已部署文件 SHA256
- `/usr/local/sbin/tb-powerd.py`: `e61025a097a3cad97f5cbb04ddfa8f749a540d4ba677a0e7bd0269ce4b6b4db5`
- `/usr/local/bin/tb-powerctl`: `5143335aa28e8cd82429ea995e4dc9491dcf9dafd05142499d9f02827371f4f6`
- `/usr/lib/systemd/system-sleep/tb-power-v2-sleep`: `19ad1fc532a46622dcab592fbe35ef67b41869332ca8f5345d4910b3aa06f584`
- `/etc/tb-powerd.conf`: `cc9e9618cab07ed40426157d18142ef4c3fc72eb7bd3393713401c340ea06f6a`

## 已通过真实 `s2idle` 测试证据
- **T3** (`eb2c64f6`, 无 Pogo): `PASS`, `sleep=190.34s`, `succ+=1`, `fail+=0`
- **T4** (`2cfa2a46`, 驱动绑定): `PASS`, `sleep=115.26s`, `succ+=1`, `fail+=0`
- **T4.1** (`e7071dbd`, 有 Pogo `kb_connect_status=1`): `PASS`, `sleep=41.22s`, `succ+=1`, `fail+=0`
