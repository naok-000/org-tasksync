# 同期設計のTLA+モデル

コードを書く前に、同期の設計が4つの規則を守るかをTLCで全探索して確かめるモデルである。対象はコードではなく設計案なので、通ってもコードの正しさは保証しない。

## 確かめる設計

- 各端末は「1つのfieldの編集」をeventとして持つ。eventは、置き換えた値を`base`として記録する。
- 共有storeには端末ごとに追記専用のlogを置き、各logはその端末だけが書く。pushは自分のeventをlogへ写し、pullは全logのeventを手元に足す。
- 表示する値は、他のeventに置き換えられていないevent、つまりheadのうち、Lamport clockが最大のものである。clockが等しい時は端末番号の大きい方を選ぶ。選ばれなかったheadは競合として残る。
- iPhoneでは、編集するとその場でeventになる。
- Emacsでは、利用者がorg fileを編集する。importは変わったfileをeventにし、`base`には同期が最後にfileへ書いた値を入れる。materializeは勝った値をfileに書くが、fileに未importの編集が残っている間は書かない。

## 規則

| 規則 | 平易な言い方 |
| --- | --- |
| `NoLostTyping` | 利用者が書いた値は、本人が上書きした場合を除いて消えない |
| `NoSilentOverwrite` | 編集が置き換えるのは、その利用者が見ていた値だけである |
| `EventuallyAgree` | 編集が止まって同期が続けば、全端末の表示が同じ値に揃う |
| `NoDeadlock` | 全端末が揃う前に、同期が進めなくなる事はない |

## 実行

```sh
./check.sh          # designが通り、各壊れた変種がそれぞれの規則で落ちる事を確かめる
./check.sh design   # 1つのconfigだけ流し、TLCの出力を見る
```

nixが要る。TLCは`nixpkgs#tlaplus`から取り、1.7.4で確かめた。全体で十数秒かかる。

壊れた変種は、各規則が実際に落ちうる事を示すためにある。

- `materialize-unguarded`: 未importの編集があってもfileに書く。iPhoneの編集を受け取った直後に、Emacsで打った値が消えて`NoLostTyping`が落ちる。
- `one-shared-file`: 端末ごとのlogではなく1つの共有fileを置き、pullで手元を置き換える。まだpushしていないiPhoneの編集が消えて`NoLostTyping`が落ちる。
- `base-latest`: Emacsの編集の`base`に、利用者が見ていた値ではなく端末が知る最新の値を入れる。利用者が見ていないiPhoneの編集を上書きして`NoSilentOverwrite`が落ちる。
- `prefer-own-on-tie`: clockが等しい時に各端末が自分の編集を選ぶ。MacとLinuxの表示が永久に食い違って`EventuallyAgree`が落ちる。

## 範囲

`design.cfg`は、Emacs 2台、iPhone 1台、編集3回までを全探索する。18,184状態である。

モデルが扱わない事は次のとおりである。

- 扱うのは1つのtaskの1つのfieldだけである。fieldごとに独立して勝ち負けを決める前提で、taskの作成、子task、archive、削除との競合は扱わない。
- push、pullはそれぞれ1回の不可分な操作として扱う。gitなどの輸送層での失敗や途中停止は扱わない。
- Emacsのbufferは常に保存済みとみなす。未保存のbufferとfileの食い違いは扱わない。
- 競合として残ったheadを、各端末でどう見せるかは扱わない。
- 端末が自分のlogを失う場合、例えば再installは扱わない。

## 図

`chart.cfg`はMac 1台とiPhone 1台、編集2回までの小さいconfigで、`view.mjs`は状態図に使う言葉を定める。pstackの`/statechart` skillに`Sync.tla`、`chart.cfg`、`view.mjs`を渡すと、状態図と各規則の結果が出る。
