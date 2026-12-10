# dimwake

MacBookのスリープ禁止と、蓋を閉じたときの画面の扱いを受け持つメニューバーアプリ。Moonveilの後継で、Sillのような遠隔操作アプリと共存できる。

## 2つの機能

互いを参照しない。蓋の機能は、スリープ禁止の状態をOS（`IOPMrootDomain`の`SleepDisabled`）から読む。

| 機能 | きっかけ | すること |
|---|---|---|
| スリープ禁止 | CapsLock・メニュー | `pmset disablesleep`のON/OFF。CapsLockのLEDが状態を示す |
| 蓋 | スリープ禁止中に蓋を閉じ、内蔵画面が点いたまま | 内蔵画面の明るさを0にし、ディスプレイスリープを止める（＝ロックされない） |
|  | 蓋を開ける | ロックしてから明るさを戻す |

蓋を閉じている間はロックされないので、Sillなどから何時間後でも操作できる。手元で蓋を開けた人は必ずロック画面を見る。

## インストール

```
make install
```

Moonveilとは同時に使わない（どちらも`disablesleep`と蓋を扱う）。初回はsudoersルール（`/etc/sudoers.d/dimwake`）のために管理者パスワード、CapsLockのためにアクセシビリティ権限を求められる。

## 仕組み

| 機能 | 実装 |
|---|---|
| スリープ禁止 | `sudo -n pmset disablesleep`（sudoersルールでパスワード不要） |
| 蓋の検知 | `IOPMrootDomain`の蓋の通知（`kIOPMMessageClamshellStateChange`）。外部モニターでのクラムシェルでは、通知の時点で内蔵画面がもう一覧にない（実測） |
| 内蔵画面を暗く | `DisplayServicesSetBrightness`（private API） |
| ロックさせない | `kIOPMAssertPreventUserIdleDisplaySleep`のアサーション |
| ロック | `SACLockScreenImmediate`（private API）。`com.apple.screenIsLocked`を受けてから明るさを戻す |
| CapsLock | `hidutil`でF18にリマップし、イベントタップで捕捉。LEDは`IOHIDDeviceSetValue` |

アプリが落ちても、次の起動で`disablesleep`は保存した状態に戻る。アサーションはプロセスと一緒に消える。

外部モニターでのクラムシェルでは、macOSが内蔵画面を切るので蓋の機能は何もしない（開けてもロックしない）。暗くしたあとで外部モニターにつないでクラムシェルになったときも、内蔵画面が消えた時点で取りやめる。

蓋とディスプレイのイベントは `log show --last 1h --predicate 'subsystem == "com.dimwake.app"'` で見られる。
