# Dimwake

蓋を閉じたMacBookを起こしたままにして、画面だけを消すメニューバーアプリ。

AIエージェントに長い作業を任せたまま蓋を閉じ、その様子を[Sill](https://github.com/Saffsanity/sill)でiPhoneやiPadから見て操作するために作った。

## できること

- **CapsLockで切り替える**：CapsLockを押すとスリープ禁止がオンになり、CapsLockのLEDが点く。もう一度押すとオフになる。メニューからも切り替えられる。
- **蓋を閉じると画面が消える**：スリープ禁止中に蓋を閉じると、内蔵画面の明るさを0にしてバックライトを消す。
- **蓋を開けるとロックされる**：ロックしてから明るさを戻すので、蓋を開けた人は必ずロック画面を見る。
- **Sillを妨げない**：蓋を閉じている間はロックもディスプレイスリープもさせない。何時間たっても、Sillから画面を見て操作できる。

電源アダプターも外部モニターもいらない。
外部モニターをつないだクラムシェルでは何もしない（開けてもロックしない）。

## 純正のコマンドとの違い

`sudo pmset disablesleep 1`を実行すれば、蓋を閉じてもMacはスリープしなくなる。
ただ、内蔵画面は蓋の内側で点いたままになり、蓋を開けてもロックはかからない。
Dimwakeはこのコマンドを土台に、蓋を閉じたら画面を消し、開けたらロックする処理を足している。

`caffeinate`のようにアサーションでスリープを止める方法では、電源と外部モニターがないと蓋を閉じた時点でスリープする。

逆に、蓋を閉じたときにロックするアプリ（Dimwakeの元になった[Moonveil](https://github.com/kosei28/moonveil)など）とは、Sillを一緒に使えない。
蓋を閉じたままロックされたMacは、Sillに画面が映らず、解除もできないからだ。
そのためDimwakeは、ロックを蓋を開けたときまで遅らせている。

## 注意

- スリープ禁止中は、蓋を閉じてもCPUは動き続ける。カバンに入れると熱がこもり、電池も減る。
- CapsLockで切り替える間は、CapsLock本来の大文字の切り替えは使えない。メニューの「Use CapsLock to Toggle」を外すと元に戻る。
- 内蔵画面の明るさとロックには、macOSのprivate APIを使っている。macOSの更新で動かなくなる可能性がある。

## インストール

```
make install
```

macOS 13以降。
初回はsudoersルール（`/etc/sudoers.d/dimwake`）のために管理者パスワードを、CapsLockのためにアクセシビリティ権限を求められる。
Moonveilとは同時に使わない（どちらも`disablesleep`と蓋を扱う）。

アンインストールは`make uninstall`。
アプリを終了してスリープ禁止を戻し、sudoersルール、アクセシビリティ権限、設定を消す。
「Launch at Login」をオンにしていた場合は、先にメニューで外しておく。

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
