# Garminの記録を取り込む案の調査

> 作成: 2026-11-13
> きっかけ: 外部テストの友人から「Garminではできないの？」と質問があった
> 対象: Garmin用の記録アプリを作る案ではなく、**Garminで記録したデータをFootballGPSに読み込む案**。実装するかは公開後に判断する（`docs/公開準備.md` §3.5）
> 注意: Web調査は公式の資料が少なく、利用者の掲示板や第三者の記事に頼った部分がある。実装を決めるときは、実際のGarminの時計で記録したファイルで確かめる

---

## 1. 結論

- **取り込みはできる見込み。** 現実的な経路は、Garmin Connectの**Webサイト**から記録の元のファイル（FIT）を書き出し、iPhoneの「ファイル」アプリ経由でFootballGPSに渡す方法だけ
- **今の分析は、ほとんどがそのまま使える見込み。** FootballGPSの分析は、ほぼすべてGPSの点列（時刻・位置・速度・精度）と心拍から計算しており、FITファイルにはこれらが入っている。アジリティ（方向転換）も、今は加速度ではなくGPSから計算しているので対象になる
- **前提が1つある。** 時計の記録間隔を「1秒ごと」にしてもらう必要がある。Garminの既定の「スマート記録」では保存される点が間引かれ、スプリントや方向転換を正しく数えられない
- **弱点は手間。** Apple Watchのように自動では届かず、記録のたびにWebサイトから書き出して読み込む操作が要る。Garminの公式のAPIは、新規の受け付けが止まっている
- **規模の目安**: FITの読み取りと、読み込みの画面・処理で、中くらいの機能1つ分。Garmin用の記録アプリを作るより、ずっと小さい

## 2. 取り込みの経路

| 経路 | 手間 | 取れるデータ | 制約 | 判断 |
|---|---|---|---|---|
| **A. FITファイルを書き出して読み込む** | 記録ごとに、Garmin ConnectのWebサイトで「Export Original」→ZIPを展開→FootballGPSで開く | GPSの点列（位置・速度・精度）、心拍、消費カロリー | スマホのGarmin Connectアプリからは書き出せないとの報告がある（Webサイトが必要）。書き出したZIPは展開が要る | **現実的な唯一の経路** |
| B. GPX／TCXを書き出して読み込む | Aと同じ | 位置・時刻・心拍（拡張タグ）。速度と精度は入らないか、入らないことが多い | 速度を位置から計算し直すことになり、精度の値もない | Aより劣る。読み込めるようにする場合も補助 |
| C. Apple ヘルスケアから読む | 操作なし（Garmin Connectがヘルスケアに書き込む） | ワークアウトの時間・カロリー、心拍の一部 | **GPSの経路は書き込まれない**（複数の解説で一致） | ヒートマップなどが作れないので不可 |
| D. Garmin Connect Developer Program（Activity API） | 利用者は連携の許可だけ | 記録のファイルそのもの | 法人などが対象で、審査が要る。**2026年は新規の受け付けが止まっている**との報告が続いている。サーバーも必要 | 当面は不可 |

## 3. データの質

### 記録間隔
- Garminには「スマート記録」（既定）と「1秒ごと」の2つがある。公式の説明書では、スマート記録は長い記録向け、1秒ごとは細かい記録向けとされている
- 掲示板の報告では、スマート記録でも測定は毎秒しているが、**保存する点を間引く**。点の間が12〜15秒空いた例もある
- FootballGPSのスプリントの判定や速度の外れ値の除去、方向転換の検出は、1秒前後の間隔の点を前提にしている。**取り込みを作る場合は「1秒ごと」の設定を案内し、間隔が粗いファイルは警告する**

### FITファイルに入る項目（記録ごとの`record`）
| FITの項目 | FootballGPSの対応（`GPSPoint`、`FootballGPS/ModelsTrainingSession.swift`） |
|---|---|
| `timestamp` | `timestamp` |
| `position_lat`／`position_long`（semicircle単位、度に換算） | `latitude`／`longitude` |
| `enhanced_speed`（m/s） | `speed` |
| `enhanced_altitude` | `altitude` |
| `gps_accuracy`（m） | `horizontalAccuracy`。**FITの仕様に項目はあるが、実際のファイルに入っているかは未確認** |
| `heart_rate` | `heartRate`、心拍の記録（`heartRateSamples`） |
| セッションの`total_calories` | 消費カロリー |

- `gps_accuracy`がない場合、今の処理（精度20m以下だけを使う方向転換の検出、精度の悪い速度の山の除去、「GPSの精度が低い記録です」の表示）がそのままでは動かない。取り込んだ記録は「精度不明」として、精度に頼らない判定に切り替える必要がある

### サッカー用の記録
- 2022年以降の一部の機種（Forerunner 255／265／955／965、fēnix 7 Pro、epix Proなど、掲示板の報告）には、チームスポーツの中に「サッカー」の記録がある。GPSと心拍は記録されるが、スプリントの回数やヒートマップはGarminの標準では出ない（Connect IQの他社アプリで、スプリントの推定を出すものはある）
- 取り込みの対象は「サッカー」でも「ランニング」でもよく、GPSが記録されていれば同じように扱える

## 4. 今の分析ごとの見込み（FITを1秒ごとで記録した場合）

| 分析 | 今の計算の元 | Garminの記録で |
|---|---|---|
| 距離・時間・平均速度 | GPSの点列 | そのまま |
| 最高速度・速度の外れ値の除去 | GPSの速度と位置（`SessionDataManager.removingSpeedSpikes`）。精度の悪い点も見る | ほぼそのまま。精度の値がない場合は、位置から求めた速度との食い違いだけで判定 |
| スプリント（年齢・性別の基準） | GPSの速度とプロフィール | そのまま（記録間隔が粗いと数え漏れる） |
| アジリティ（方向転換） | **GPSの点列**（`SessionDataManager.detectAgilityEventsFromGPS`、精度20m以下の点だけ使う）。Watchの加速度は受け取っているが、判定には使っていない | 精度の値があればそのまま。なければ条件を変える必要がある |
| ヒートマップ・フィールドの自動判定 | GPSの位置（`FieldManager.detectField`） | そのまま |
| 前後半・時間帯別・スタミナ判定 | GPSの点列と時刻 | そのまま |
| 心拍のグラフ・強度 | 心拍の記録 | そのまま（Garminの光学式心拍の質による） |
| 消費カロリー | HealthKit | FITのセッションの値を使う |
| ポジション推定・レーダー・プレイヤータイプ | 上の結果 | そのまま |
| GPSの精度の表示 | `horizontalAccuracy`の中央値 | 精度の値がなければ出せない |

## 5. 作るとしたら必要な作業
1. **ファイルの受け取り**: 「ファイル」アプリや共有シートからFIT（できればZIPのままでも）を開けるようにする（書類の種類の登録、読み込みの画面）
2. **FITの読み取り**: FITはバイナリ形式。Garmin公式のFIT SDKか、オープンソースの読み取りライブラリを使う（Swiftで使えるものの選定が要る）。必要なのは`record`と`session`だけなので、最小限の読み取りを自前で書く選択肢もある
3. **変換**: `record`を`GPSPoint`の並びに、心拍を`HeartRateSample`に変換し、今の`TrainingSession`と`GPSData`として保存する。以降の分析は今の処理をそのまま通す
4. **精度不明の扱い**: `gps_accuracy`がない記録の判定を決める（§3）
5. **記録間隔の確認**: 点の間隔の中央値を見て、粗ければ「1秒ごとの記録に設定してください」と案内する
6. **案内**: Garmin ConnectのWebサイトからの書き出し方と、時計の設定の説明を、アプリ内のヘルプに足す

## 6. 判断の材料（公開後）
- 外部テストや公開後に、Garminでの利用の要望がどれだけ来るか
- 実際のGarminの時計（1秒ごとの設定）で記録したFITファイルを1つ入手し、`gps_accuracy`の有無と点の間隔を確かめる。これで§4の「そのまま」がどこまで本当か決まる
- Garminの公式のAPIの受け付けが再開されたら、自動で届く経路（D）を改めて検討する

## 出典
- 記録間隔: [Garmin Forerunner 170 説明書「Data Recording Settings」](https://www8.garmin.com/manuals-apac/webhelp/forerunner170/EN-SG/GUID-0250C3CC-9DDE-4A34-A607-CA9768F726DD-2819.html)、[Garmin Forums「data recording smart vs every second」](https://forums.garmin.com/sports-fitness/sports-fitness/f/forerunner-935/130382/data-recording-smart-vs-every-second)、[TrainAsONE「Should I disable Smart Recording on my Garmin watch?」](https://taow.trainasone.com/faqs/2022/should-i-disable-smart-recording-on-my-garmin-watch)
- FITの書き出し: [Better Workouts「How do I Import Workout from my Garmin Device?」](https://betterworkouts.helpscoutdocs.com/article/7-how-do-i-import-workout-from-my-garmin-device)、[fitmesh「Export Garmin data」](https://www.fitmesh.fit/en/blog/export-garmin-data)、[Garmin Forums「export swim activities from connect as fit file」](https://forums.garmin.com/apps-software/mobile-apps-web/f/garmin-connect-web/135335/export-swim-activities-from-connect-as-fit-file)
- ヘルスケアへの書き込み: [gadgetsandwearables「Garmin Connect and Apple Health sync」](https://gadgetsandwearables.com/2021/10/09/garmin-not-syncing-apple-health/)、[Reaction Club「How to Sync Garmin with Apple Health」](https://www.reaction-club.com/guides/garmin-apple-health)
- 公式のAPI: [Garmin Developers「Activity API」](https://developer.garmin.com/gc-developer-program/activity-api/)、[the5krunner「Garmin Freezes Developer API」](https://the5krunner.com/2026/09/14/garmin-developer-api-access-paused/)、[Garmin Forums「Connect Developer Program access — is the program still paused?」](https://forums.garmin.com/developer/connect-iq/f/discussion/440200/connect-developer-program-activity-api-access-no-response-is-the-program-still-paused/2050859)
- FITの項目: [Garmin FIT「Activity File」](https://developer.garmin.com/fit/articles/file-types/activity.html)、[FIT Record Fields Reference](https://repo.hex.pm/preview/fit_decoder/0.1.0/FIELDS.md)、[logiqx「FIT」](https://logiqx.github.io/gps-wizard/formats/fit.html)
- サッカーの記録: [Garmin Forums「please add soccer as an activity」](https://forums.garmin.com/apps-software/mobile-apps-web/f/garmin-connect-web/144143/please-add-soccer-as-an-activity/1675993)、[Garmin Forums「Pitch Pulse」](https://forums.garmin.com/developer/connect-iq/f/showcase/440827/pitch-pulse-soccer-distance-speed-and-estimated-sprints-on-garmin)

## 更新履歴
- **2026-11-13:** 作成
