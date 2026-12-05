# DESIGN: 同期の形式と、輸送層との境界

この文書は、全端末が共有するevent logの形式と、logを運ぶ輸送層の境界を定める。輸送層は当面gitで実装するが、この境界を守る別の方式に差し替えられるよう、核の処理はgitを知らない。設計の正しさの一部は`model/sync/`のTLA+モデルで確かめてあり、確かめていない部分は末尾の「未確定」に挙げる。

---

## 1. 全体の構成

処理は3つの層に分かれ、層の間はファイルだけで受け渡す。

| 層 | 役割 | 実装 |
| --- | --- | --- |
| 端末の画面 | 利用者が見て編集する | Emacsではorg file、iPhoneではアプリの画面 |
| 核 | 画面の変更をeventにし、全eventから表示する値を決める | Emacs Lisp版とSwift版の2つ |
| 輸送層 | 端末間でlog fileを運ぶ | 当面はgit |

核と輸送層が共有するのは、端末ごとの作業directoryだけである。

```text
<作業dir>/
  device          この端末のdevice ID。1行
  logs/
    <device ID>.log  端末ごとのevent log。1端末に1 file
  snapshot.json   Emacsのみ。同期が最後にorg fileへ書いた、またはorg fileから読んだ値
```

---

## 2. Event log

### 2.1 Fileと書き手

- 1つのlog fileを書くのは、file名のdevice IDを持つ端末だけである。他の端末はそのfileを読むだけである。
- log fileは追記だけで変わる。既存の行を書き換えたり消したりしない。
- 文字はUTF-8、改行はLFで、1行が1 eventである。各行は1つのJSON objectである。

この2つの約束により、どの端末がいつ同期しても、同じfileを2つの端末が同時に書き換える事は起こらない。モデルの変種`one-shared-file`は、この約束を破ると利用者の編集が消える事を示している。

### 2.2 Device ID

- device IDは、installの時に1回だけ作る。形は`<人が読む名前>-<乱数8桁の16進>`で、例えば`mac-3f9a01c2`である。
- 再installした端末は、新しいdevice IDを作る。古いIDを使い回すと`seq`が1から始まり直し、既存のeventとIDが重なるからである。

### 2.3 Eventの形

```json
{"device":"mac-3f9a01c2","seq":17,"clock":42,"task":"6c1e…","field":"todo","value":"DONE","base":"iphone-0b77d4e1:9","at":"2026-12-06T10:15:00+09:00"}
```

| key | 意味 |
| --- | --- |
| `device` | eventを作った端末のdevice ID。file名と一致する |
| `seq` | その端末で何番目のeventか。1から始まり、1ずつ増える |
| `clock` | Lamport clock。作る時点で端末が知る全eventの`clock`の最大値に1を足す |
| `task` | taskのID。org fileでは見出しの`:ID:`propertyで、UUIDである |
| `field` | 2.4の表のどれか |
| `value` | 新しい値。形は`field`ごとに2.4で決める |
| `base` | このeventが置き換えた値を書いたeventのID、つまり`<device>:<seq>`。そのfieldに値が無かった時は`null` |
| `at` | 作った時刻。人が読むためだけにあり、勝ち負けには使わない |

`base`には、利用者が編集を始めた時に画面に出ていた値のeventを入れる。端末が知る最新のeventを入れてはいけない。モデルの変種`base-latest`は、最新のeventを入れると、利用者が見ていない他端末の編集を黙って消す事を示している。

### 2.4 Field

勝ち負けはtaskとfieldの組ごとに独立して決める。

| `field` | `value`の形 | 例 |
| --- | --- | --- |
| `title` | 文字列 | `"牛乳を買う"` |
| `body` | 文字列。見出しのmetadataの後から次の見出しまでのorg text | `"2本\n"` |
| `todo` | TODO keywordの文字列 | `"TODO"`、`"DONE"`、`"CANCELLED"` |
| `priority` | `"A"`、`"B"`、`"C"`、または`null` | `"A"` |
| `tags` | 文字列の配列。昇順に並べる | `["errand","home"]` |
| `scheduled` | org timestampの文字列、または`null` | `"<2026-12-07 Mon 09:00>"` |
| `deadline` | org timestampの文字列、または`null` | `null` |
| `parent` | 親taskのID、または`"file:<org file名>"` | `"file:inbox.org"` |
| `archived` | 真偽値 | `true` |

taskの作成は、新しい`task`に対する各fieldのeventの集まりで表す。作成専用のeventは置かない。削除は扱わず、archiveで代える。

### 2.5 表示する値の決め方

taskとfieldの組ごとに、次の手順で値を決める。

1. その組のeventのうち、他のeventの`base`に名前が出ないものを集める。これをheadと呼ぶ。
2. headのうち`clock`が最大のものを勝ちとする。`clock`が等しい時は、`device`をUTF-8のbyte列として比べ、大きい方を勝ちとする。
3. 勝ちの`value`を表示する。勝たなかったheadは、同時に起きた編集で負けた側であり、logに残り続ける。

同じeventの集まりからは、どの端末でも同じ勝ちが選ばれなければならない。モデルの変種`prefer-own-on-tie`は、`clock`が等しい時に自分の編集を選ぶと、端末間の表示が永久に揃わない事を示している。

---

## 3. 輸送層の境界

輸送層は、作業directoryの`logs/`を他の端末と同じにするだけの部品である。eventの中身は読まず、勝ち負けも知らない。

### 3.1 輸送層が提供する操作

| 操作 | 結果 |
| --- | --- |
| `push` | 共有先にある自分のlog fileを、手元の自分のlog fileと同じにする |
| `pull` | 共有先にある他端末のlog fileを、手元の`logs/`に写す |

どちらの操作も、途中で止まっても再実行すれば同じ結果に至らなければならない。

### 3.2 輸送層が守る約束

- `pull`は自分のlog fileを書き換えない。
- `pull`で写すfileは、手元の同じfileの内容で始まっていなければならない。そうでなければ写さずに失敗を報告する。この確認により、輸送層の不具合や共有先の巻き戻しでeventが消える事を防ぐ。
- `push`も同様に、共有先の自分のfileが手元の内容の先頭部分でなければ、上書きせずに失敗を報告する。

この約束を満たせば、git、rsync、WebDAV、object storageのどれでも輸送層になれる。

### 3.3 Gitでの実装

- 共有先は、端末ごとのlog fileだけを持つgit repositoryである。作業directoryの`logs/`を、そのclone先にする。`device`と`snapshot.json`は端末に固有なので、cloneの外に置く。
- `push`は、自分のlog fileの差分をcommitしてpushする。pushが先を越されて拒まれた時は、fetchしてrebaseし、再びpushする。各端末は自分のfileしか変えないので、rebaseで内容が競合する事は無い。
- `pull`は、fetchしてrebaseする。rebaseの前後で、3.2の先頭部分の確認を行う。

iPhoneでgitを動かす方法は未確定である。6の「未確定」を参照する。

---

## 4. Emacs側

Emacsでは利用者がorg fileを直接編集するので、核はorg fileと`snapshot.json`を比べて編集を見つける。

- `snapshot.json`は、taskとfieldの組ごとに、同期が最後にorg fileへ書いた、またはorg fileから読んだ値と、その値のeventのIDを持つ。
- importは、org fileの値が`snapshot.json`と違う組をeventにする。`base`には`snapshot.json`が持つeventのIDを入れる。その後、`snapshot.json`をorg fileの値に更新する。
- materializeは、勝った値をorg fileに書き、`snapshot.json`も同じ値に更新する。
- materializeは、org fileにimportしていない編集が残っている間は書かない。具体的には、materializeの直前にimportをもう一度行い、bufferに未保存の変更がある間は書かない。モデルの変種`materialize-unguarded`は、この確認を外すと利用者が打った値が消える事を示している。
- 同期の順序は、import、`push`、`pull`、import、materializeである。`push`と`pull`の間も利用者は編集できるので、2回目のimportを省いてはいけない。

---

## 5. 2つの核を揃える仕組み

Emacs Lisp版とSwift版が同じ勝ちを選ぶ事を、共通のtest dataで確かめる。

- `spec/vectors/`に、入力のlog fileの組と、期待する表示値と負けたheadの一覧を置く。
- 両方の実装のtestが、同じ`spec/vectors/`を読んで比べる。
- 勝ち負けの規則を変える時は、先に`spec/vectors/`を変える。

---

## 6. 未確定

次の事はまだ決めていない。モデルで確かめていない事も含む。

- 負けたheadを利用者にどう見せるか。org fileでは見出しの下に置く案があるが決めていない。
- `parent`の同時編集で、AをBの子に、BをAの子に同時にした時の循環の扱い。モデルに加えてから決める。
- archiveと他のfieldの編集が同時に起きた時の扱い。モデルに加えてから決める。
- どの見出しを同期の対象にするか。TODO keywordを持つ見出しだけにするか、子の見出しを`body`に含めるかを決めていない。
- iPhoneでの輸送層の実装。libgit2を使う案と、git hostingのHTTP APIを使う案がある。
- logが増え続ける事への対処。当面は増えるに任せる。
- 共有先に置くlogの暗号化。当面はprivate repositoryに置く前提とする。
