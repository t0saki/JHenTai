> **This is a personal fork of [jiangtian616/JHenTai](https://github.com/jiangtian616/JHenTai).** It adds client-side filtering for the Popular and Ranklist pages, clearer H@H download results, and a personal recommender that is trained on the device from your own favorites. Android arm64 builds and unsigned iOS builds are on the [Releases](https://github.com/t0saki/JHenTai/releases) page; both install next to the official app. The rest of this section is in Chinese; the upstream README follows below it.

# JHenTai Fork

[jiangtian616/JHenTai](https://github.com/jiangtian616/JHenTai) 的个人 fork，代码在 `fork` 分支。相对上游多了三样东西：

| 改动 | 说明 |
|---|---|
| 推荐页 | 新增一个标签页。用你自己的收藏在设备上训练一个模型，给站点上的新图排序。标签和封面都参与。 |
| 热门 / 排行筛选 | 这两个页面可以像搜索页一样按分类、语言、标签、关键词、评分、页数筛选。 |
| H@H 下载结果 | 下载请求没被站点接受时明确提示失败；在本应用里已经用 H@H 下载过的图库，再次下载前会先确认。 |

## 安装

- 到 [Releases](https://github.com/t0saki/JHenTai/releases) 下载：
  - **Android**：`JHenTai-fork-*-arm64-v8a.apk`，只出 arm64 的包。
  - **iOS**：`JHenTai-fork-*-unsigned.ipa`，要求 iOS 15.1 或更高。这个包没有签名，不能直接安装，要用 AltStore、SideStore、Sideloadly 或自己的开发者账号签名后安装。
- 包名（iOS 上是 Bundle ID）是 `top.jtmonster.jhentai.fork`，桌面上显示为 "JHenTai Fork"，可以和官方版同时安装，数据互相独立。
- **更新**：从 Releases 下载的包在启动时检查本仓库有没有更新的构建（设置 → 高级 → "启动应用时检查更新"可以关掉）。有的话弹出提示，点"查看"打开发布页，下载后直接覆盖安装。它比的是构建序号，也就是发布名最后那个数字，不是版本号：上游版本没变时 fork 自己也会出新的构建。
- **iOS 上用 AltStore 更新**：把 `https://raw.githubusercontent.com/t0saki/JHenTai/fork-altsource/AltSource.json` 添加为源，并且从这个源里安装一次，之后有新构建时 AltStore 会提示。直接拿 IPA 文件装的不算从源安装，收不到提示。SideStore 可以添加同一个源，但它只在版本号变大时提示，上游版本没变的那些构建它不会提示。
- 从官方版迁移：在官方版里导出数据，到 Fork 版导入，然后重新登录。导出只包含阅读进度、快速搜索、屏蔽规则、搜索历史和浏览历史，应用设置和已下载的图库不会带过来。
- 在两台设备之间搬推荐数据：见下面的"导出与导入"。

## 使用

### 推荐页

1. 登录后打开"推荐"标签页，点"开始同步收藏并建立推荐"。首次同步会读完整个收藏夹并补全每本的标签，请求有限速，一万条收藏大约需要二十分钟，期间要保持 App 打开。中断后点"继续同步"接着跑。
2. 同步完成后自动训练并给出第一批推荐。之后下拉刷新，或者等 App 启动时自动刷新（距上次完成超过 6 小时才会触发）。
3. 右上角的筛选决定"从哪些新图里挑"，默认是 `language:chinese$`，可以改成任意搜索条件。
4. 长按卡片：
   - **为什么推荐**：列出把这本往上推和往下拉的特征。
   - **不感兴趣**：从列表移除，并在下次训练时作为强负样本。
   - **搜索该画师**：有画师标签时出现。
5. 设置 → 推荐：
   - 启动时自动刷新、候选保留天数（21 / 30 / 60）、每次刷新抓取页数上限（4 / 8 / 16）；
   - 画师旧作（不显示，或每 20 / 10 / 5 本最多 1 本，默认 10）：列表里最多放多少旧作，选"不显示"时也不去搜；
   - 封面参与排序（默认开）、每次刷新分析封面数上限（150 / 300 / 600）、封面分析的进度和上次错误；
   - 封面模型列表（下载、导入、切换、删除）、推理后端（CPU、XNNPACK，Android 上另有 NNAPI，iOS 上另有 Core ML）、线程数（2 / 4）、测试封面模型、比较推理后端；
   - "我的口味"：模型里权重最高和最低的特征；
   - 导出推荐数据、导入推荐数据；
   - 立即刷新、重新训练模型、重新全量同步收藏、清空推荐数据。

收藏、候选、模型、封面向量和 H@H 下载记录存在设备本地的一个独立数据库文件里，筛选条件和几项设置存在 App 自己的配置里。推荐功能对站点只发读取类请求：收藏列表、搜索结果页、元数据接口和封面缩略图，不会修改收藏或任何账号设置。只有在你点了下载某个封面模型时，才会访问 Hugging Face 或 GitHub，这些请求不带站点的 cookie。

#### 封面模型

封面由一个小的图像模型来看。设置 → 推荐 → "封面模型"里列出四个，可以装多个，同一时间用其中一个：

| 模型 | 大小 | 怎么得到 | 特点 |
| --- | --- | --- | --- |
| `anime_ages_mnv3_384` | 17 MB | 随安装包提供 | 默认。小而快 |
| `animetimm_mnv4s_384` | 74 MB | 用 Hugging Face 令牌下载，或手动下载后导入 | 更准，也最快（耗时约为默认的 0.6 倍） |
| `animetimm_mnv3l_384` | 81 MB | 同上 | 准确度与上一个相当，速度与默认相同 |
| `wd_vit_v3_224` | 89 MB | 直接下载，不需要账号 | 准确度与上面两个相当，但最大、最慢（耗时约为默认的 5 倍） |

耗时的倍数是在开发机的 CPU 上量的，换一台设备会有出入。

- **下载**：点"下载"。文件下完后核对 SHA-256，再用一张内置图片自检，两样都通过才算装好；装好后点"使用"才会切换。下载走 App 网络设置里的代理，可以取消，不支持断点续传。下完时如果正在刷新，要等这次刷新结束才检查。
- **需要令牌的两个**：它们在 Hugging Face 上要先同意条款才能下载，所以不随包分发。登录 Hugging Face，在模型页面（列表里有"打开网页"）同意条款，再到账号设置里建一个访问令牌，只读的就够；如果是细粒度令牌，要勾上读取受限仓库的权限。点"下载"时把令牌贴进弹窗。令牌只用于这一次下载，不保存、不写日志，只发给 `https://huggingface.co`，跟随跳转到别的主机时不带。
- **导入**：也可以自己在浏览器里下载模型页面上的 `model.onnx`，点"导入文件"选中它。App 按 SHA-256 认出是哪个模型，自检通过后装好。文件必须是原样的。
- **切换以后**：封面向量按每次刷新的上限逐步重算，缩略图多半还在本地图片缓存里，一般不用重新下载；重算到够训练之前，排序里暂时没有封面这一项。每本图库只存一个模型的向量，所以再换回去也要重算。

"测试封面模型"用一张内置图片跑一遍，显示与离线参考结果的相似度（应为 1）和每张封面的耗时。

#### 推理后端

默认用 CPU。其余几个结果相同，只影响速度，快不快要看设备。能选哪些取决于平台：

- **XNNPACK**：另一套针对手机 CPU 优化的实现。
- **NNAPI**（Android）：交给 Android 的硬件加速接口（GPU / NPU / DSP，取决于厂商驱动）。Android 15 起这个接口已被标记为过时。
- **Core ML**、**Core ML (NN)**（iOS）：交给 Core ML（GPU / 神经网络引擎）。两项的区别是模型被转换成哪种格式：前一项是较新的 ML Program，后一项是较旧的 NeuralNetwork，哪个快因模型和设备而异。

"比较推理后端"会用当前模型把本平台的各个后端跑一遍，列出是否可用、相似度和每张封面的耗时，照着挑就行。选 CPU 以外的后端时先自检，结果不对就不切换；每次分析封面前还会再核对一次，不对就改回 CPU 并在设置页提示。如果 App 在使用某个后端时异常退出，下次也会自动改回 CPU。线程数可选 2 或 4。

#### 导出与导入

设置 → 推荐 → "导出推荐数据"把推荐的全部状态打成一个 zip 文件，用来备份，或者搬到另一台设备上（Android 和 iOS 之间通用）。

- **里面有什么**：推荐数据库的一份完整快照（收藏、候选、训练出的权重、封面向量和打分）、推荐设置、推荐页的筛选条件。勾选"包含模型文件"时再加上下载或导入的封面模型，默认不带；内置模型从不导出。文件里有你的收藏列表，注意保管。
- **怎么拿到文件**：生成后可以"保存到…"或"分享"。手机上超过 64 MB 的文件（一般是带了模型的）只能分享。
- **导入**：选中文件后先整体检查，全部通过才询问是否替换。检查的内容有：压缩包的结构和大小、数据库的结构和内容、模型文件的 SHA-256 和自检、数据是否属于当前登录的账号。确认后，本机的推荐数据、推荐设置和筛选条件换成文件里的；推理后端和线程数保持本机的。检查没通过或中途失败，本机的数据都不变。正在刷新时不能开始导入；询问期间才开始的刷新，会在确认导入时被取消。
- **封面向量和模型**：向量是哪个模型算的，就要有那个模型才用得上。文件里没带、本机也没装时，确认框会提示：导入后改用别的模型，这些向量会逐步重算。想保住它们，先在本机装好那个模型，或者导出时带上模型文件。

不导出也能在新设备上重建：重新同步收藏、重新训练即可，只是封面向量要重算，需要令牌的模型要重新下载或导入。

### 热门 / 排行筛选

站点本身对这两个页面几乎不支持筛选，所以筛选在本地完成：

- **热门**：分类交给站点筛（`f_cats`），其余条件在本地筛。
- **排行**：站点忽略所有筛选参数，全部在本地筛。匹配太少时自动往后翻页，连续翻 5 页后暂停，点一下继续。
- 列表页上的标签不全时，会通过元数据接口补全再判断。
- 关键词支持站点语法里常用的部分：`-` 排除、`~` 任一、引号、`命名空间:标签`（含 `f:` `a:` 等缩写）、`$` 精确匹配、词尾 `*`、`uploader:`、`title:`。其它限定词（如 `gid:`、`weak:`）不支持，会被当成普通文字。
- 不带 `$` 的词从标签里任意一个单词的开头匹配（`breasts` 能匹配 `big breasts`），带 `$` 的词只匹配完整标签、不匹配标题。这两点在站点上实测过，行为相同。

## 推荐系统的实现

### 思路

只有一个用户、只有"收藏了"这一种正反馈，所以做的是基于内容的排序：把每本图库表示成一组稀疏特征，用带 L2 正则的逻辑回归学出"哪些特征让你更可能收藏"，再给新图打分。模型只有几万个权重，训练和打分都在设备上完成，不依赖任何服务器。

标签说不清画风，所以另有一路看封面：用一个小的图像模型把封面缩略图变成向量，再学一个"像不像你收藏的封面"的分数，叠加到标签分数上。

### 架构

```mermaid
flowchart TB
    subgraph SITE["E-Hentai / ExHentai（只读）"]
        FAV["收藏列表页"]
        LIST["搜索结果页"]
        GDATA["元数据接口 gdata"]
        THUMB["封面缩略图"]
    end

    GATE["RecRequestGate<br/>限速、重试、冷却"]

    subgraph SYNC["同步服务"]
        FS["RecFavoriteSync<br/>收藏：全量遍历 / 增量"]
        FC["RecFeedCrawl<br/>订阅流新图 + 画师旧作"]
        MS["RecMetadataSync<br/>补全标签"]
    end

    DB[("fork_recommend.sqlite<br/>rec_gallery · rec_favorite · rec_candidate<br/>rec_weight · rec_cover · rec_kv · rec_hh")]

    BG["随包背景样本<br/>6 万条公开元数据"]
    FE["extractFeatures<br/>标签 · 分类 · 页数 · 标题括号词 · 上传者"]
    TRAIN["训练（独立 Isolate）<br/>逻辑回归 + Adagrad"]
    SCORE["打分"]
    ONNX["图像模型（ONNX）<br/>内置、下载或导入"]
    COVER["RecCoverBranch<br/>封面向量 · 岭回归打分头"]
    UI["推荐页<br/>为什么推荐 · 不感兴趣"]
    OTHER["详情页 · 设置页<br/>收藏 · 我的口味"]
    SVC["RecommendService<br/>编排一次刷新"]

    FAV --> GATE
    LIST --> GATE
    GDATA --> GATE
    GATE --> FS
    GATE --> FC
    GATE --> MS
    FS --> DB
    FC --> DB
    MS --> DB
    DB --> FE
    BG --> FE
    FE --> TRAIN
    TRAIN -->|"权重"| DB
    DB --> SCORE
    FE --> SCORE
    SCORE -->|"分数"| DB
    THUMB -->|"先读图片缓存，下载限速"| COVER
    ONNX --> COVER
    DB --> COVER
    COVER -->|"向量 · 封面分数"| DB
    DB -->|"读取时合并封面分数、加新图加成、排序并排列"| UI
    UI -->|"不感兴趣"| DB
    OTHER -->|"收藏变化"| DB
    DB --> OTHER
    SVC -.-> SYNC
    SVC -.-> TRAIN
    SVC -.-> SCORE
    SVC -.-> COVER
```

### 一次刷新做了什么

`RecommendService` 按顺序执行，界面不直接读写数据库，都经过它。任何一步被取消或出错，已经落库的数据都保持有效：

1. **同步收藏**。首次是全量遍历（游标和已读行在同一个事务里保存，可断点续跑）；之后只读前几页，遇到整页都是已知收藏就停。翻了 5 页还没接上已知收藏时，改为下次做一遍全量。
2. **抓取候选**。读取订阅流的搜索结果页，直到上次见过的最高 gid 为止；达到页数上限时，更早的那部分新图会被跳过。
3. **补全元数据**。列表页不带完整标签，所以对缺标签的收藏和候选调用元数据接口，每次 25 本。
4. **训练**。满足下列任一条件才重新训练：收藏增减累计 20 本以上、补全了标签的收藏比上次训练时多 20 本以上、距上次训练超过 7 天、首次全量同步已完成但还没有模型。有标签的收藏不足 30 本时不训练。设置里的"重新训练模型"不受这些条件限制。
5. **打分**。对还没用当前模型打过分的候选打分。排序和排列的结果不存库，读取列表时才算。
6. **清理**。删除超过保留期的候选。标记过"不感兴趣"的不删，否则它们会再次出现。放在找旧作之前：过期的候选不该再决定去搜谁，也不该挡住同一本被重新找到。
7. **找旧作**。要已有模型，并且设置里的"画师旧作"不是"不显示"。从列表里最靠前的 50 本新图（不算旧作）依次取画师，没有画师标签的取社团；画师（或社团）超过 2 个的合集不算。每次刷新最多搜 2 个，在订阅流的条件下各搜一页他们的作品，补进候选。搜过之后再做一遍第 3 步和第 5 步，所以找到的旧作在这次刷新里就有标签和分数。同一个画师或社团 90 天内不重复搜，这期间即使他再出新图也一样：找到的旧作过了保留期就从列表里消失，要到下次搜到才会再出现，免得没被收藏的那几本每隔几周回来一次。
8. **分析封面**（可在设置里关掉）。前七步做完并记为一次完成的刷新之后才开始，所以中途退出不影响前面的结果。给还没有向量的封面算向量，每次刷新有数量上限：名额一半给最新 600 本收藏里还没算过的，另一半给候选（其中一半是标签分数最高的，一半是随意挑的），收藏补齐后全部给候选。然后在需要时重新训练封面打分头，并给候选算封面分数。

### 特征

所有样本（收藏、背景样本、候选）都走同一个 `extractFeatures`：

| 前缀 | 来源 | 例子 |
|---|---|---|
| `t:` | 标签，不含 `language` / `reclass` / `temp` 命名空间 | `t:artist:xxx`、`t:female:yuri` |
| `k:` | 分类 | `k:doujinshi` |
| `p:` | 页数分桶，7 档，边界 11 / 21 / 31 / 51 / 101 / 201 | `p:2` |
| `b:` | 标题和日文标题里括号内的词，统一小写并折叠全角字符 | `b:c105`、`b:中国翻訳` |
| `u:` | 上传者 | `u:xxx` |

标题括号词能带来标签里没有的信息：展会场次、汉化组、画师的另一种写法。在训练样本里出现不到 2 次的特征会被丢掉。

### 训练样本

- **正样本**：你的收藏。权重随收藏时间衰减，但保留下限：`0.4 + 0.6 × 2^(−收藏至今天数 / 365)`。收藏页不显示收藏时间时，改用在收藏列表里的名次：`0.4 + 0.6 × (1 − 名次 / 总数)`。
- **负样本**，前两类全部使用，再用第三类补足到正样本的 3 倍：
  - 标记过"不感兴趣"的候选，权重 3；
  - 出现在候选里超过 14 天仍未收藏的，旧作（见[列表的排列](#列表的排列)）除外：它们大多没有机会显示，又集中在你喜欢的画师身上，算进来会把这些画师的权重压低。标记过"不感兴趣"的旧作仍然是负样本；
  - 随包的背景样本：从[公开的元数据转储](https://github.com/URenko/e-hentai-db)的全部中文图库里等概率随机抽取的 6 万条（2007 – 2026 年，近年的图库多，样本也多），约 8 MB。里面只有图库的公开元数据（标题、标签、分类、页数、上传者），不含任何使用者的收藏或账号信息。它告诉模型"一般的图库长什么样"。
- 收藏本身不会被当成负样本；收藏的其它版本（同一个 root gid）在收藏的元数据补全之后也不会。

### 模型

- 稀疏逻辑回归，Adagrad 随机梯度下降，3 轮，学习率 0.1，L2 系数 1e-4。
- 样本顺序由固定种子的 xorshift32 洗牌决定，所以同样的数据总是得到同样的模型。Dart 实现移植自离线评测用的 Python 参考实现，`test/fork/recommend/rec_trainer_test.dart` 用一个基准样例校验两者：洗牌顺序完全一致，权重误差不超过 1e-6。
- 训练在独立的 Isolate 里进行，不阻塞界面。约 1.9 万正样本加 5.7 万负样本、5 – 6 万个特征，在开发机上训练一次只要几秒，可以用 `REC_BENCHMARK=1 flutter test test/fork/recommend/rec_benchmark_test.dart` 复现。
- 打分就是把一本图库出现的特征的权重相加。展示排序时给新图一点加成：`分数 + 0.3 × 2^(−发布至今天数 / 7)`。
- "为什么推荐"直接取这本图库里权重最高的至多 4 个和最低的至多 2 个特征（权重太接近 0 的不列），所以解释和打分用的是同一份数据。

### 列表的排列

候选按加成后的分数从高到低排好、去掉被本地屏蔽规则挡住的之后，再排列一次才显示。原因是旧作和新图分数相同时，旧作被收藏的可能性要低得多，而且大多是在同一画师有新图出现的时候才被收藏；只按分数排，列表前面会被少数画师的大量旧作占满。

- **旧作**：通过搜画师或社团找到、并且找到时已经发布超过 30 天的图库。从订阅流来的不论多早发布都不算。
- **数量**：搜同一个画师或社团找到的旧作，只留分数最高的 3 本。每 N 个位置最多放 1 本旧作，N 是设置里的"画师旧作"，默认 10；选"不显示"时一本也不放，也不去搜。
- **旧作要凭分数占位置**：轮到可以放旧作时，它的分数要高于这个位置能放的最好的新图，否则仍然放新图。新图全部放完以后，剩下的旧作依次接在后面，不再受 N 的限制。
- **同一画师隔开**：同一画师的两本图库至少相差 8 个位置，两本旧作至少相差 25 个。没有画师标签的图库按社团算；旧作另外还算在搜到它的那个画师或社团名下。隔得不够的先让后面的图库上来；如果接下来的 400 本里一本合适的都没有，就不再隔开，直接放分数最高的新图，没有新图了才放旧作。
- 这些数值来自离线评测。Dart 实现对照一份 Python 参考实现，`test/fork/recommend/rec_ranking_test.dart` 用它生成的样例校验两者的顺序完全一致。

### 封面分支

- **图像模型**：ONNX 格式，用 ONNX Runtime 在独立的 Isolate 里推理（默认 CPU、2 线程），算完一批就释放。输入是等比缩放到模型的输入边长（384 或 224）、白底补成正方形的封面缩略图，输出 1280 维或 768 维向量；归一化后量化成 int8 存库，每张约 1 KB。
- **四个模型**，都只用作特征提取器：
  - `anime_ages_mnv3_384`（内置）：[deepghs/anime_style_ages](https://huggingface.co/deepghs/anime_style_ages) 的 MobileNetV3，去掉了分类层。文件不在仓库里，见 `assets/fork/cover/README.md`。
  - `animetimm_mnv4s_384`、`animetimm_mnv3l_384`：[animetimm/mobilenetv4_conv_small.dbv4-full](https://huggingface.co/animetimm/mobilenetv4_conv_small.dbv4-full) 和 [animetimm/mobilenetv3_large_100.dbv4-full](https://huggingface.co/animetimm/mobilenetv3_large_100.dbv4-full)，Danbooru 标签模型，取它们的 `embedding` 输出。GPL-3.0，需要同意条款，仓库、Release 和安装包里都没有这两个文件。
  - `wd_vit_v3_224`：[SmilingWolf/wd-vit-tagger-v3](https://huggingface.co/SmilingWolf/wd-vit-tagger-v3)（Apache-2.0）去掉标签分类层、输入改为 224、权重量化到 8 位后的版本，放在本仓库的 `fork-assets-1` Release 里。
- **换模型**：向量和打分头都记着模型的名字，只用当前模型的那些；别的模型留下的向量被忽略，轮到那本图库重算时被覆盖。
- **推理后端**：用 CPU 以外的后端时会把模型的输入尺寸固定下来（XNNPACK 和 NNAPI 只接手尺寸固定的节点，Core ML 不固定会更慢），它们接不了的节点仍由 CPU 执行。不同后端的结果只差在舍入上，算出的向量通用，换后端不用重算。
- **下载**：一个独立的 `HttpClient`，只沿用 App 的代理设置，不经过站点请求用的 cookie、请求头和拦截器。跳转由代码自己逐个跟随：令牌只加在发往 `https://huggingface.co` 的请求上，从 https 跳到 http 时直接报错。
- **打分头**：正样本是最近至多 800 本有向量的收藏，负样本是至多 2400 本有向量的非收藏（收藏的其它版本除外）。各维标准化后做岭回归，闭式解，用 Cholesky 分解求，λ = 3 × 样本数，在独立的 Isolate 里训练。至少要有 100 本收藏和 200 本非收藏的向量才训练；样本数增长一成或距上次训练超过 7 天后重训。
- **合并**：在推荐页读取排序时进行，`分数 = 标签分数 + 0.5 × σ标签 × (封面分数 − μ封面) / σ封面`，均值和标准差在当前候选上计算。没有封面分数的候选分数不变；有封面分数的候选不足 30 本时不合并。"为什么推荐"里会多一行，写明封面贡献了多少。
- **出错时**：封面这一路的错误只记在设置页的"上次错误"里，标签排序照常。推理库让 App 异常退出时：用的是 CPU 以外的后端（加载、每次推理和释放都有记录），下次就改回 CPU；用的是 CPU（只记录加载和首次推理），连续 3 次后封面分析自动暂停。两种情况设置页都有提示，自检通过或换模型后恢复。
- **iOS 的后台**：App 退到后台时，封面分析做完手头这张就停，剩下的留给下一次刷新；"正在使用推理库"的记录也先撤掉，回到前台时如果还在用再写回去。系统会挂起并随时结束后台的 App，这不该被当成推理库出错。同理，测试 CPU 以外的后端时如果 App 中途进过后台，失败或超时不作数：不改后端，下次再试。
- **导出与导入**：导出用 `VACUUM INTO` 取数据库的快照。导入把文件当作不可信的输入，分几步：
  - zip 由一段只读的解析代码处理：限定每一项的大小、核对 CRC，从不用包里的名字拼路径。
  - 文件里的数据库在交给 SQLite 之前，先由 App 自己的代码检查第一页：版本必须是当前版本（更早的版本还没有导出功能），表的清单必须整个在这一页上、行数和总大小都很小，不能有统计表。SQLite 一打开文件就会把表的清单和统计表读完，而一个构造出来的文件可以让这两样没有尽头，或者用几 KB 声称出几个 GB。
  - 然后只读打开，核对结构（只允许本版本自己建的表和索引，不许有触发器、视图，表里不许有表达式），再查上限（每张表的行数、单个值的大小、特征的数量和总大小、全部内容相对文件大小的倍数）。查上限时不把值读进内存，每张表最多读到超限的那一行为止：这时文件的结构还没验证过，页可以互相指来指去，表可以没有尽头。
  - 不对文件做 `integrity_check`：它会顺着索引往下走，而一个几千层深的索引能让它把栈用光、直接结束 App。也用不着它：文件有没有在传输中损坏由 zip 的 CRC 判断，而文件里的索引从头到尾不会被用到，只按上限读各表的行。
  - 通过后把各表的行拷进一个由 App 自己建表的暂存库，原文件随即删除。之后的检查都在暂存库上做：用 App 自己的解析代码把之后会读到的每个值读一遍，核对账号。这样检查看到的和最后写入的是同一份数据，不受文件里的排序规则或索引影响。
  - 确认后把暂存库 `ATTACH` 到正在用的数据库上，在一个事务里逐表替换，失败就整体回滚。设置和筛选条件存在另一个数据库里，进不了同一个事务，所以事务里只记下"待应用"的内容，提交后再写入并删掉这条记录；如果 App 在两步之间被结束，下次启动时补做。其中的设置只应用一次：补做时不会盖掉这期间用户改过的设置。
  - 临时文件放不下或写不进去时，提示的是存储空间的问题，不会说文件已损坏。
  - 只跟设备有关的几项记录（限流冷却、异常退出记录、后端的问题提示）不导入，也不被覆盖。

### 对站点的请求

对站点页面和接口的请求都经过同一个 `RecRequestGate`，串行执行；封面缩略图来自图片服务器，单独限速。下面的限制只约束推荐功能自己，App 其它页面照常：

| 项目 | 限制 |
|---|---|
| 列表页 | 相邻两次至少间隔 3.5 秒 |
| 元数据接口 | 连续 4 次后停 5 秒 |
| 同一请求 | 最多尝试 3 次 |
| 被站点限流、拦截或返回 429 | 6 小时内不再发任何请求，重启 App 也不会绕过 |
| 一次全量收藏同步 | 最多 400 次请求，超出的部分下次接着跑 |
| 一次刷新的订阅流 | 默认 8 页，最多 16 页，首次 5 页；另加至多 2 页画师旧作 |
| 封面缩略图 | 一次刷新最多分析 300 张（可设为 150 或 600）。先读 App 的图片缓存，缓存里没有的才下载：相邻两次下载至少间隔 400 毫秒，不自动重试，连续 8 张失败就停。失败的封面 7 天后再试；如果它之后再没有一张成功（多半是网络问题），第一次失败的 6 小时后就可以再试 |

### 效果

按周滚动回测：每周用截至当时的收藏训练，给那一周新发布的图库排序，看后来实际收藏的那些排在哪。排在前 10% 的候选能覆盖后来收藏的七成左右（随机是一成），AUC 约 0.93。回测用的是成熟后的标签，新图刚发布时标签较少，实际效果会低一些；不同账号的数字也会不同。

封面分支是后加的。在一次离线对比里，加上封面分数后 AUC 提高 0.005（内置模型）到 0.008 – 0.010（另外三个），排在前 10% 的候选覆盖的收藏多出 3 到 5 个百分点；这一项的抽样误差约 ±2.5 个百分点，所以四个模型在它上面分不出高下。

## 跟随上游

"Fork sync" 工作流每天运行一次（北京时间清晨；GitHub 的定时任务常常晚几个小时，偶尔会漏掉一天）：

1. 查上游最新的正式发布。`fork` 分支已经包含它，就什么都不做。
2. 否则把这个发布对应的提交合并进来。只合正式发布，不跟上游的 `master`：上游还没发布的代码不会进到 fork 的包里。想逐日跟 `master`，把工作流里的 `UPSTREAM_FOLLOW` 改成 `branch`。
3. 合并没有冲突，就在合并结果上跑全部测试，通过才推送到 `fork`。只有 `pubspec.lock` 这类由工具生成的文件冲突时不算冲突：直接采用上游的版本，fork 多出来的那几项由每次测试和构建时的 `flutter pub get` 在各自的工作目录里补上。
4. 推送后启动 "Fork build"，出两个平台的包并创建 Release，发布说明里附上游这一版的更新内容；AltStore 的源随后更新。App 里的更新提示和 AltStore 的提示都是这一步之后才有的。

需要人处理的时候，这次运行会以失败结束，GitHub 会给仓库所有者发通知，运行页面的摘要里写着原因和做法：

- **合并有冲突**：`fork` 保持原样，摘要列出冲突的文件和手动合并要用的命令。手动合并并推送以后，下一次运行接着往下做。
- **上游动了 fork 自己的地方**：上游在 `lib/src/fork`、`scripts/fork` 这类 fork 专用的目录里加了或改了文件，或者 fork 改过的某个文件在上游被删掉、改名了。这两种情况 git 不一定报冲突，但都不自动合并，按冲突处理。
- **测试没通过**：不推送。
- **构建失败**：一般就是没有发布，下一次运行再试。如果失败的只是最后更新 AltStore 源的那一步，Release 其实已经出来了，到那次构建的页面点 "Re-run failed jobs" 补上即可。
- **上游改了它的构建工作流**（`build_publish.yml`）：合并和发布照常进行，只是提醒看一眼 `fork_android.yml` 要不要跟着改，比如 Flutter 的版本。

几点做法：

- 上游的工作流文件不会被合进来，`.github/workflows/` 始终是 fork 自己的版本。工作流内置的令牌不允许推送改了工作流文件的提交，而且上游新增的工作流一旦合进来就会在 fork 里运行。
- 同步时，上游的代码只在只有读权限的任务里运行（测试）。有写权限的任务（推送、启动构建）只执行工作流文件里写明的步骤，推送前核对要推的正是测试过的那个提交。
- 构建时，上游的构建脚本照常运行，但那些任务既没有写权限也拿不到签名密钥：APK 先用一把当场生成、用完即弃的临时密钥构建出来，另一个任务再把签名换成正式的，那个任务不检出仓库，只运行签名工具，并核对签出来的证书指纹。创建 Release 和推送 AltStore 源的任务同样不执行仓库里的任何文件，发布的 APK 还要和签名任务报出的校验和一致。
- 这些只保护仓库和签名密钥。自动跟随本身意味着：上游发布的代码不经人看就会被构建、签名、发布，然后出现在更新提示里。信得过上游的发布才适合这样用，这和直接安装官方版是同一种信任。
- 不需要额外的令牌或密钥。
- 手动运行时可以选 `release`：`auto`（上游有新发布才构建，默认）、`never`、`always`。

## 代码结构

fork 的代码集中在 `lib/src/fork/`，对上游文件只做挂钩、小修正和构建配置（三十多个文件、四百多行），方便跟进上游更新。

| 路径 | 内容 |
|---|---|
| `lib/src/fork/recommend/` | 推荐：数据库、特征、训练、打分、列表的排列、同步服务、编排服务 |
| `lib/src/fork/recommend/cover/` | 封面分支：图像模型、封面向量、打分头、分数合并 |
| `lib/src/fork/recommend/transfer/` | 推荐数据的导出与导入 |
| `lib/src/fork/recommend/page/` | 推荐页、设置页、对话框 |
| `lib/src/fork/filter/` | 热门 / 排行的本地筛选与标签补全 |
| `lib/src/fork/l18n/` | fork 新增的文案（英文、简体中文） |
| `assets/fork/` | 背景样本；封面模型的自检文件和来源说明 |
| `test/fork/` | 以上各部分的测试 |
| `ios/fork/` | iOS 上 ONNX Runtime 的来源，见其中的 README |
| `lib/src/fork/update/` | 检查 fork 自己的更新，取代上游的检查 |
| `.github/workflows/fork_android.yml` | 构建与发布：Android arm64 和未签名的 iOS 包，并更新 AltStore 的源 |
| `.github/workflows/fork_sync.yml` | 每天跟随上游的发布：合并、测试、推送、启动构建 |
| `scripts/fork/` | 以上两个工作流用到的脚本和它们的测试 |

## 自己构建

1. Fork 本仓库，把默认分支设为 `fork`，在仓库设置里启用 Actions。
2. 生成一个签名密钥库（别名 `upload`，库密码与密钥密码相同），添加两个仓库 secret：`FORK_KEYSTORE_BASE64`（密钥库文件的 base64）和 `FORK_KEYSTORE_PASSWORD`。
3. 内置的封面模型不在仓库里，构建时从本仓库名为 `fork-assets-1` 的 Release 下载并校验 SHA-256。在自己的 fork 里需要先建一个同名 Release，把同一个文件传上去（文件来源见 `assets/fork/cover/README.md`），否则构建会停在下载这一步。
4. 在 Actions 里手动运行 "Fork build"。它先跑测试，再分别构建两个平台，默认还会创建 Release；两个平台和 Release 都可以在运行时取消勾选。
   - Android：校验包名，以及包里有内置模型和推理库；签名在单独的任务里做，签完核对证书的 SHA-256。用自己的密钥时，把工作流里的 `EXPECTED_CERT_SHA256` 换成自己证书的指纹（`keytool -list -v -keystore <文件>` 里的 SHA256，去掉冒号、改成小写）。
   - iOS：不签名。校验 Bundle ID、最低系统版本、包里有且只有内置模型、主程序导出了推理库的入口。
   - 要求的平台只要有一个没成功（失败、超时、排不上机器），就不创建 Release。
   - iOS 默认用 `macos-26-intel` 运行器。在本仓库里，Apple 芯片的运行器（`macos-26`、`macos-15`）和上游用的 `xcode-27` 多次排不上：15 分钟分不到机器，任务就被自动取消。运行器可以在运行时改选。

5. 定时任务在 fork 出来的仓库里默认是停用的。想让它每天跟随上游，到 Actions 页面把 "Fork sync" 启用一次。

本地跑测试：`flutter test`。本地构建 iOS 之前先运行 `ios/fork/fetch_onnxruntime.sh`：ONNX Runtime 的 CocoaPods 包已经下载不到，改为从 NuGet 上的官方包里取，原因和做法见 `ios/fork/README.md`。

## 已知限制

- 只在 Android 平板上实际使用过。iOS 的包只确认了能编译、包里的内容齐全，没有在任何 iOS 设备上运行过；桌面平台没有验证。
- iOS：Core ML 的两个后端一次也没有运行过，是否可用、是否更快，以设备上"比较推理后端"的结果为准。App 退到后台后很快被系统挂起，同步、刷新和模型下载只在前台进行；挂起时没做完的网络请求会失败，回到前台再试即可。
- 导出与导入只用生成的测试数据验证过，没有拿真实设备上的数据走过一遍。导入的检查偏严，如果自己导出的文件被判为损坏，日志里会写明是哪一项没通过。
- 导入的检查保证一个坏文件改不了本机的数据，但不保证检查很快结束：刻意构造、又在上限以内的文件可以让它跑上很久（期间界面可用，推荐功能被占着，结束 App 即可中止），也不排除能让 App 直接退出；本机的数据都不会变。只导入自己导出的文件不会遇到。
- 在站点上或别的客户端里取消的收藏，要到下一次全量同步才会被发现：在设置里点"重新全量同步收藏"，或者新增收藏多到增量同步接不上时自动触发。
- 列表页解析沿用上游的解析器，fork 只补充了收藏时间和收藏夹标记的提取。这部分只在 Minimal+ 显示模式的真实页面上核对过，其它显示模式没有专门验证。
- 推荐只从订阅流，以及列表靠前的新图的画师 / 社团的作品里挑，不会去抓搜索条件之外的图库。改了搜索条件后，之前点开过的旧候选会保留到过期。
- 因为数量限制没有列出的旧作仍然是候选：设置页的"候选画廊"数量包含它们，所以可能比列表里的多；分析封面的名额也可能用在它们身上。
- H@H 的重复下载确认只认本应用里发起的下载，在网页或别的客户端里下载过的不会提示；清空推荐数据时这份记录也会一起清掉。
- 封面分支的推理只在开发机的 CPU 上核对过（四个模型与离线参考结果的余弦都是 1.0）。在 Android 设备上的速度和内存占用因机型而异，可以用设置里的"测试封面模型"实测。
- XNNPACK 和 NNAPI 在开发时一次也没有真正跑过（开发机的推理库不带这两个后端），只确认了安装包里的推理库带着它们。是否可用、是否更快，以"比较推理后端"在设备上的结果为准。
- 用令牌下载模型没有对着真实的受限文件走通过，只在本地模拟的服务器上测过，包括跳转时不带令牌这一点。
- Android 上用 CPU 以外的后端时，如果恰好在分析封面的过程中划掉 App，会被当成一次异常退出而改回 CPU，重新选一次即可。
- AltStore 的源和 App 里的更新提示都没有在设备上验证过。源的格式是照着上游那份可用的源和 AltStore 的文档写的。
- 自动跟随上游靠的是 GitHub 的定时任务。公开仓库 60 天没有活动，定时任务会被停用（工作流在快到期时会自己续上，这个办法没有官方的说法）；也有定时任务无故不再触发的情况。发现很久没有同步时，到 Actions 页面手动运行一次 "Fork sync"，或者把它停用再启用。

---

以下是上游 README 原文。

![platform](https://img.shields.io/badge/Platform-Android%20%7C%20iOS%20%7C%20Windows%20%7C%20MacOS%20%7C%20Linux-brightgreen)
![last-commit](https://img.shields.io/github/last-commit/jiangtian616/JHenTai)
[![downloads](https://img.shields.io/github/downloads/jiangtian616/JHenTai/total)](https://github.com/jiangtian616/JHenTai/releases)
[![downloads](https://img.shields.io/github/downloads/jiangtian616/JHenTai/latest/total)](https://github.com/jiangtian616/JHenTai/releases)
![star](https://img.shields.io/github/stars/jiangtian616/JHenTai)
[![issue](https://img.shields.io/badge/chat-issue-brightgreen)](https://github.com/jiangtian616/JHenTai/issues/new)
[![telegram](https://img.shields.io/badge/chat-telegram(Chinese_Mainly)-brightgreen)](https://t.me/+PindoE9yvIpmOWI9)

# JHenTai

English | [简体中文](https://github.com/jiangtian616/JHenTai/blob/master/README_cn.md) | [한국어](https://github.com/jiangtian616/JHenTai/blob/master/README_kr.md)

[Q&A](https://github.com/jiangtian616/JHenTai/wiki/Common-Questions)

## Description

A manga app for E-Hentai, supporting Android & iOS & Windows & MacOS & Linux.

Still in development stage, welcome to submit issues or feature requests.

## Download & Install

[<img src="https://raw.githubusercontent.com/jiangtian616/JHenTai/master/badges/download_from_github.png" 
      alt="Download from GitHub" 
      height="60">](https://github.com/jiangtian616/JHenTai/releases)
[<img src="https://raw.githubusercontent.com/jiangtian616/JHenTai/master/badges/get_it_on_obtainium.png" 
      alt="Get it on Obtainium" 
      height="60">](https://apps.obtainium.imranr.dev/redirect?r=obtainium://app/%7B%22id%22%3A%22top.jtmonster.jhentai%22%2C%22url%22%3A%22https%3A%2F%2Fgithub.com%2Fjiangtian616%2FJHenTai%22%2C%22author%22%3A%22jiangtian616%22%2C%22name%22%3A%22JHenTai%22%2C%22preferredApkIndex%22%3A0%2C%22additionalSettings%22%3A%22%7B%5C%22includePrereleases%5C%22%3Afalse%2C%5C%22fallbackToOlderReleases%5C%22%3Atrue%2C%5C%22filterReleaseTitlesByRegEx%5C%22%3A%5C%22%5C%22%2C%5C%22filterReleaseNotesByRegEx%5C%22%3A%5C%22%5C%22%2C%5C%22verifyLatestTag%5C%22%3Afalse%2C%5C%22sortMethodChoice%5C%22%3A%5C%22date%5C%22%2C%5C%22useLatestAssetDateAsReleaseDate%5C%22%3Afalse%2C%5C%22releaseTitleAsVersion%5C%22%3Afalse%2C%5C%22trackOnly%5C%22%3Afalse%2C%5C%22versionExtractionRegEx%5C%22%3A%5C%22v(.*)%5C%22%2C%5C%22matchGroupToUse%5C%22%3A%5C%22%241%5C%22%2C%5C%22versionDetection%5C%22%3Atrue%2C%5C%22releaseDateAsVersion%5C%22%3Afalse%2C%5C%22useVersionCodeAsOSVersion%5C%22%3Afalse%2C%5C%22apkFilterRegEx%5C%22%3A%5C%22%5C%22%2C%5C%22invertAPKFilter%5C%22%3Afalse%2C%5C%22autoApkFilterByArch%5C%22%3Atrue%2C%5C%22appName%5C%22%3A%5C%22JHenTai%5C%22%2C%5C%22appAuthor%5C%22%3A%5C%22JTMonster%5C%22%2C%5C%22shizukuPretendToBeGooglePlay%5C%22%3Afalse%2C%5C%22allowInsecure%5C%22%3Afalse%2C%5C%22exemptFromBackgroundUpdates%5C%22%3Afalse%2C%5C%22skipUpdateNotifications%5C%22%3Afalse%2C%5C%22about%5C%22%3A%5C%22https%3A%2F%2Fgithub.com%2Fjiangtian616%2FJHenTai%2Fblob%2Fmaster%2FREADME.md%5C%22%2C%5C%22refreshBeforeDownload%5C%22%3Afalse%7D%22%2C%22overrideSource%22%3Anull%7D)

[<img src="https://raw.githubusercontent.com/jiangtian616/JHenTai/master/badges/add_to_altstore.png" 
      alt="Add to AltStore" 
      height="60">](https://intradeus.github.io/http-protocol-redirector?r=altstore://source?url=https://raw.githubusercontent.com/jiangtian616/JHenTai/refs/heads/master/altsource/AltSource.json)
[<img src="https://raw.githubusercontent.com/jiangtian616/JHenTai/master/badges/add_to_sidestore.png" 
      alt="Add to SideStore" 
      height="60">](https://intradeus.github.io/http-protocol-redirector?r=sidestore://source?url=https://raw.githubusercontent.com/jiangtian616/JHenTai/refs/heads/master/altsource/AltSource.json)
[<img src="https://raw.githubusercontent.com/jiangtian616/JHenTai/master/badges/add_to_feather.png" 
      alt="Add to Feather" 
      height="60">](https://intradeus.github.io/http-protocol-redirector?r=feather://source/https://raw.githubusercontent.com/jiangtian616/JHenTai/refs/heads/master/altsource/AltSource.json)

Install for Android: download .apk according to your device architecture and install.

- arm64-v8a：Suitable for Android phones with 8th generation ARM processor(common choice)
- armeabiv-v7a：Suitable for Android phones with 7th generation ARM processor
- x86_64：rare

Install for iOS: download .ipa, then use [AltStore](https://altstore.io) or SideLoadly to sign.

- You can get easier installation and updates by adding [AltStore Repo](https://intradeus.github.io/http-protocol-redirector?r=altstore://source?url=https://raw.githubusercontent.com/jiangtian616/JHenTai/refs/heads/master/altsource/AltSource.json)

Install for Windows: download Windows_xxx.zip, then unpack it.

- If you use a proxy server, set proxy address at network setting page.
- If you're using Windows 11 and can't launch app, try to run jhentai.exe in compatibility mode.
- If it's blocked by Windows Defender, Please trust it.

Install for MacOS(No maintenance): download .dmg.

- Trust it in system setting.
- If you use a proxy server, set proxy address at network setting page.

Install for Linux(No maintenance): download Linux-amd64.deb or Linux-x86_64.AppImage due to your platform, then install
or execute it (You may need to install webkit2gtk-4.1).

Fedora-based dnf linux distro:

```bash
sudo rpm --import https://meeks233.github.io/Jhentai-rpm/fedora/RPM-GPG-KEY-jhentai
sudo curl -fsSL -o /etc/yum.repos.d/jhentai.repo https://meeks233.github.io/Jhentai-rpm/fedora/jhentai.repo
sudo dnf install -y jhentai
```


- If you use a proxy server, set proxy address at network setting page.

## Update

Update for Android: download .apk according to your device architecture and install.

Update for iOS: download .ipa, then use [AltStore](https://altstore.io) or SideLoadly to sign.

Update for Windows: Delete old unpacked directory directly, then download latest Windows_xxx.zip, unpack it.

Update for MacOS(No maintenance): download .dmg.

Update for Linux(No maintenance): Delete old and download the latest product.

## Help With Translation

Please submit a PR if you want to help with translation.

[steps](https://github.com/jiangtian616/JHenTai#Translation)

## Develop Motivation

My first project With Flutter. I aim at getting familiar with Flutter during development. Devices I use include Android
phone, Ipad and Windows computer. E-hentai apps I used before have several bugs, and I don't understand source code
because I have no development
experience with Android or ios, so I choose JHenTai to become my first Flutter Project.

2022.08.20 After five months of development, JHenTai has gradually become more and more strong, and I have completely
refactored some codes for gallery page, reading page, download, etc.
which are written at the beginning stage. I tried my best to extract the commonality between different page and style to
reduce coupling,
in order to benefit the development of new features. I would be very grateful if any kind of you could give me some
advice on coding style,
design patterns and anything related to Flutter development or participate in the development of JHenTai.

2022.10.29 I have been more familiar with basic Flutter development, and I'll focus on another area from now on.
So updates for JHenTai will be less than previous, but I'll still handle bugs or issues in time。

## References & Thanks

Layout and style references:

- [FEhviewer](https://github.com/honjow/FEhViewer) : Mainly
- [EHPanda](https://github.com/tatsuz0u/EhPanda)
- [EHViewer](https://gitlab.com/NekoInverter/EhViewer)

Tag translation:

- [EhTagTranslation](https://github.com/EhTagTranslation/Database)

Tag order optimization:

- [e-hentai-db](https://github.com/ccloli/e-hentai-db)
- [e-hentai-tag-count](https://github.com/mokurin000/e-hentai-tag-count)
- [EhSyringe](https://github.com/EhTagTranslation/EhSyringe)

App translation：

- [andyching168](https://github.com/andyching168) [kenny03211](https://github.com/kenny03211) [NeKoOuO](https://github.com/NeKoOuO) 繁體中文(台灣)
- [lucas-04](https://github.com/lucas-04) Português brasileiro
- [qlife1146](https://github.com/qlife1146) 한국어
- [bropines](https://github.com/bropines) Russian

mush thanks to these projects and people🙇‍

## Screenshots

### Mobile Layout

<img width="250" src="screenshot/mobile_v2.jpg"/>

### Tablet Layout

<img width="770" src="screenshot/tabletV2.png"/>

### Desktop Layout

<img width="770" src="screenshot/desktop1.png"/>

### Gallery & Search

<img width="250" style="margin-right:10px" src="screenshot/mobile_v2.jpg"/><img width="250" style="margin-right:10px" src="screenshot/search.jpg"/> 

### Gallery Detail

<img width="250" src="screenshot/detail.png" style="margin-right:10px" /><img width="250" src="screenshot/archive.jpg" style="margin-right:10px" />

### Setting & Download

<img width="270" src="screenshot/setting_en.jpg" style="margin-right:10px" /><img width="250" src="screenshot/download.jpg" style="margin-right:10px" />

### Read

<img width="250" src="screenshot/read.jpg" /><img src="screenshot/read_double_column.png" /><img src="screenshot/read_continuous_scroll.png" />

## Main Features

-   [x] Mobile, tablet, desktop layout(3 kinds)
-   [x] Vertical, horizontal, double column read page layout(4 kinds)
-   [x] GalleryPage, Popular, Favorite, Watched, History, support multiple gallery list style
-   [x] search, search suggestion, tap tag to search, file search, jump to a certain page
-   [x] online reading and download, support restore download task, support synchronize updates after the uploader has
    uploaded a new version
-   [x] archive download and automatic unpacking and reading
-   [x] support loading local images and read
-   [x] support assign priority to download task manually
-   [x] support assign group to gallery and archive
-   [x] favorite, rating, torrent, archive, statistics, share
-   [x] password login, Cookie login, web login
-   [x] support EX site(domain fronting optional)
-   [x] vote for Tag, watch and hidden tags
-   [x] comment, vote for comment
-   [x] Fingerprint unlock

## Translation

> [languageCode](https://github.com/unicode-org/cldr/blob/master/common/validity/language.xml)
>
> [countryCode](https://github.com/unicode-org/cldr/blob/master/common/validity/region.xml)

1. Copy `/lib/src/l18n/en_US.dart ` and rename to `{your_languageCode}_{your_countryCode}.dart`
2. Rename classname in new file(optional)
3. Modify k-v pairs in method `keys` ,translate values to your language

Now you can submit your PR, I'll do the remaining things. Or you can go on with:

4. Enter `/lib/src/l18n/locale_text.dart ` , add a new k-v pair in method `keys`
   => `{your_languageCode}_{your_countryCode} : {your_className}.keys()`
5. Enter `/lib/src/consts/locale_consts.dart`, add a new k-v pair in
   property `localeCode2Description`: `{your_languageCode}_{your_countryCode} : {languageDescription}` to describe your
   language.

## About compiling

1. You need to manage your Android signing by yourself,
   check https://docs.flutter.dev/deployment/android#signing-the-app
2. Just run this project via IDEA or VSCode simply.

## About code contribution

1. There is no fixed requirement for branch names. You can make changes on your local master branch and submit a PR.
2. For changes that are large in scope or involve interactions between multiple modules, code submitted via Vibe Coding by developers without code review capability will not be accepted. Such code often fails to follow the project's existing coding conventions, is harmful to code extensibility, and its correctness cannot be guaranteed.
3. A single PR should focus on the minimal feature scope. If multiple features are involved, please submit separate PRs.

## Developer Documentation

On desktop platforms(Windows/MacOS/Linux), you can pass a gallery url via command line argument, so that external
software can use JHenTai as a reader and open a gallery directly:

```bash
# open a gallery on launch
JHenTai.exe -g "https://e-hentai.org/g/1234567/abcdef1234/"
JHenTai.exe --gallery="https://exhentai.org/g/1234567/abcdef1234/"

# single image page url is also supported
JHenTai.exe -g "https://e-hentai.org/s/abcdef1234/123456-0"
```

- `-g` / `--gallery <url>`: open the gallery (or image page) on launch, other arguments are ignored. If no valid url is
  provided, the app starts normally.
- If a password/biometric lock is enabled, the gallery opens after unlocking.
- On MacOS, launch the executable inside the app bundle to pass arguments, e.g.
  `/Applications/JHenTai.app/Contents/MacOS/JHenTai -g <url>` (double-clicking in Finder doesn't pass arguments).

## Main Dart Dependencies

- [get](https://pub.flutter-io.cn/packages/get): dependency management, state management, l18n, NoSQL
- [dio](https://pub.flutter-io.cn/packages?q=dio): network
- [extendedImage](https://pub.flutter-io.cn/packages/extended_image): image
- [drift](https://pub.flutter-io.cn/packages/drift): database
