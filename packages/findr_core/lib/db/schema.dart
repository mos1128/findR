/// schema —— **DDL 以本文件为准**；动表要同步迁移脚本与相关仓储。
/// （PRAGMA 与连接参数由驱动层负责）。
///
/// **v1 条目已冻结**，见下方迁移纪律。
///
/// 以「一条 DDL = 一个数组元素」拆分而非整段多语句字符串：原生 `execute`
/// execute 只执行多语句字符串的第一条，逐条 exec 才能让 better-sqlite3 与 op-sqlite 行为一致。
/// Dart 侧 `package:sqlite3` 没有这个限制，但**数组形状保留**：一是 v1 的历史已冻结，
/// 二是逐条执行能把报错定位到具体语句（迁移写错时报错信息会直接指出是哪一条）。
/// 注意 trigger 的 body 里含 `;`，因此绝不能靠分号切分字符串，必须手写字面量数组。
///
/// ─────────────────────────────────────────────────────────────
/// 迁移纪律（改这个文件之前请先读完）
/// ─────────────────────────────────────────────────────────────
/// 1. **每个版本的语句数组一旦发布就冻结**，只能追加新版本，绝不回头改旧的。
///    旧数组是「历史」：改它会让已经升过级的设备与新装设备长出不同的表。
/// 2. 数组里的顺序就是执行顺序，且每个版本整体跑在一个事务里（见 migrate.dart）。
/// 3. 删列不能靠 `ALTER TABLE ... DROP COLUMN`：SQLite 拒绝删除被 CHECK 约束引用的列，
///    而本项目几乎所有枚举列都带 CHECK。唯一可行做法是「建新表 → 拷贝 → 删旧表 → 改名」，
///    并且因为 cards.category_id 外键指向 categories，重建期间必须临时关掉外键
///    （`withoutForeignKeys`）。重建 cards 后还要 `INSERT INTO cards_fts(cards_fts) VALUES('rebuild')`
///    把全文索引接回来，否则检索会静默返回空。
library;

/// v1：初版建库。**已冻结，勿改**（结构类型 / 业务状态 / 关联人 / 周期还在的这一版）
const List<String> schemaV1Statements = <String>[
  r'''CREATE TABLE IF NOT EXISTS categories (
  id             TEXT PRIMARY KEY,
  name           TEXT NOT NULL UNIQUE,
  emoji          TEXT,
  description    TEXT,
  structure_type TEXT NOT NULL CHECK (structure_type IN ('item','todo','procedure')),
  sort           INTEGER NOT NULL DEFAULT 0,
  is_preset      INTEGER NOT NULL DEFAULT 0
)''',

  r'''CREATE TABLE IF NOT EXISTS locations (
  id        TEXT PRIMARY KEY,
  parent_id TEXT REFERENCES locations(id),
  name      TEXT NOT NULL,
  sort      INTEGER NOT NULL DEFAULT 0
)''',

  // 同一父节点下不允许重名（NULL 在 UNIQUE 里互不相等，故用表达式索引兜住根节点）
  r'''CREATE UNIQUE INDEX IF NOT EXISTS idx_locations_parent_name
  ON locations(COALESCE(parent_id, ''), name)''',

  r'''CREATE TABLE IF NOT EXISTS aliases (
  id          TEXT PRIMARY KEY,
  kind        TEXT NOT NULL CHECK (kind IN ('entity','location')),
  name        TEXT NOT NULL,
  card_id     TEXT,
  location_id TEXT,
  UNIQUE (kind, name)
)''',

  r'''CREATE TABLE IF NOT EXISTS settings (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
)''',

  // structure_type 允许 NULL：P1 解析完成前的草稿态
  //
  // ask / path_suggestion / path_matched 承接 P1 输出中无法从其他列推导的信息：
  //   ask             —— 非空时记忆流展示补问入口（需求 5.1 轻量追问补偿），用户编辑后清空即「最多一次」
  //   path_suggestion —— 位置失配时模型的猜测，供用户点选或新建（需求四「匹配不到才让用户点选或新建」）
  //   path_matched    —— 本次 path 是否命中已有位置树，「path 命中率 ≥ 80%」的统计依据
  //
  // needs_confirm 是**已退役的残留列**（「待确认」功能整条已删）：
  // 保留不动是因为 SQLite 删列必须重建整张表（见本文件顶部第 3 条），而它
  // NOT NULL DEFAULT 0、读写两侧都已摘除，留在那里零成本；老备份包带着它也能正常导入。
  r'''CREATE TABLE IF NOT EXISTS cards (
  id               TEXT PRIMARY KEY,
  status           TEXT NOT NULL CHECK (status IN ('pending_transcript','pending','active','archived')),
  needs_confirm    INTEGER NOT NULL DEFAULT 0,
  needs_organize   INTEGER NOT NULL DEFAULT 0,
  structure_type   TEXT CHECK (structure_type IN ('item','todo','procedure') OR structure_type IS NULL),
  category_id      TEXT REFERENCES categories(id),
  entity           TEXT,
  path_ids         TEXT,
  path_names       TEXT,
  item_status      TEXT CHECK (item_status IN ('in_stock','lent','used','discarded')),
  todo_status      TEXT CHECK (todo_status IN ('open','done','dropped')),
  procedure_status TEXT CHECK (procedure_status IN ('draft','ready')),
  steps            TEXT,
  related_person   TEXT,
  due_at           TEXT,
  cycle            TEXT,
  transcript       TEXT,
  desc_text        TEXT,
  images           TEXT,
  audio_path       TEXT,
  vision_analyzed  INTEGER,
  tags             TEXT,
  confidence       REAL,
  ask              TEXT,
  path_suggestion  TEXT,
  path_matched     INTEGER,
  source           TEXT CHECK (source IN ('photo','voice','text')),
  retry_count      INTEGER NOT NULL DEFAULT 0,
  next_retry_at    TEXT,
  last_error       TEXT,
  created_at       TEXT NOT NULL,
  updated_at       TEXT NOT NULL
)''',

  r'''CREATE INDEX IF NOT EXISTS idx_cards_status_retry ON cards(status, next_retry_at)''',
  r'''CREATE INDEX IF NOT EXISTS idx_cards_category ON cards(category_id)''',
  r'''CREATE INDEX IF NOT EXISTS idx_cards_path ON cards(path_names)''',
  r'''CREATE INDEX IF NOT EXISTS idx_cards_updated ON cards(updated_at DESC)''',

  // 全文索引：外部内容表 + trigram（中文子串匹配）
  r'''CREATE VIRTUAL TABLE IF NOT EXISTS cards_fts USING fts5(
  transcript, desc_text, entity, tags,
  content='cards', content_rowid='rowid',
  tokenize='trigram'
)''',

  r'''CREATE TRIGGER IF NOT EXISTS cards_ai AFTER INSERT ON cards BEGIN
  INSERT INTO cards_fts(rowid, transcript, desc_text, entity, tags)
  VALUES (new.rowid, COALESCE(new.transcript,''), COALESCE(new.desc_text,''), COALESCE(new.entity,''), COALESCE(new.tags,''));
END''',

  r'''CREATE TRIGGER IF NOT EXISTS cards_ad AFTER DELETE ON cards BEGIN
  INSERT INTO cards_fts(cards_fts, rowid, transcript, desc_text, entity, tags)
  VALUES ('delete', old.rowid, COALESCE(old.transcript,''), COALESCE(old.desc_text,''), COALESCE(old.entity,''), COALESCE(old.tags,''));
END''',

  r'''CREATE TRIGGER IF NOT EXISTS cards_au AFTER UPDATE ON cards BEGIN
  INSERT INTO cards_fts(cards_fts, rowid, transcript, desc_text, entity, tags)
  VALUES ('delete', old.rowid, COALESCE(old.transcript,''), COALESCE(old.desc_text,''), COALESCE(old.entity,''), COALESCE(old.tags,''));
  INSERT INTO cards_fts(rowid, transcript, desc_text, entity, tags)
  VALUES (new.rowid, COALESCE(new.transcript,''), COALESCE(new.desc_text,''), COALESCE(new.entity,''), COALESCE(new.tags,''));
END''',
];

/// v2：移除「结构类型 / 业务状态 / 关联人与周期」。
///
/// 为什么是重建而不是 DROP COLUMN：`structure_type` 被 CHECK 引用，SQLite 不允许删；
/// 而且我们要删的列横跨 cards 与 categories 两张表。
///
/// 重建顺序：先 categories 后 cards。**必须先关外键**（migrate.dart 的 withoutForeignKeys）：
/// cards.category_id 指向 categories，开着外键 DROP TABLE 会触发隐式删除而被约束拒绝。
///
/// 7 个被丢弃的列（无一处参与检索，真机验证后确认对产品只有噪音贡献）：
///   cards: structure_type / item_status / todo_status / procedure_status / related_person / due_at / cycle
///   categories: structure_type
const List<String> v2Statements = <String>[
  // ── categories ──
  r'''CREATE TABLE categories_new (
  id          TEXT PRIMARY KEY,
  name        TEXT NOT NULL UNIQUE,
  emoji       TEXT,
  description TEXT,
  sort        INTEGER NOT NULL DEFAULT 0,
  is_preset   INTEGER NOT NULL DEFAULT 0
)''',
  r'''INSERT INTO categories_new (id, name, emoji, description, sort, is_preset)
     SELECT id, name, emoji, description, sort, is_preset FROM categories''',
  r'''DROP TABLE categories''',
  r'''ALTER TABLE categories_new RENAME TO categories''',

  // ── cards ──
  r'''CREATE TABLE cards_new (
  id              TEXT PRIMARY KEY,
  status          TEXT NOT NULL CHECK (status IN ('pending_transcript','pending','active','archived')),
  needs_confirm   INTEGER NOT NULL DEFAULT 0,
  needs_organize  INTEGER NOT NULL DEFAULT 0,
  category_id     TEXT REFERENCES categories(id),
  entity          TEXT,
  path_ids        TEXT,
  path_names      TEXT,
  steps           TEXT,
  transcript      TEXT,
  desc_text       TEXT,
  images          TEXT,
  audio_path      TEXT,
  vision_analyzed INTEGER,
  tags            TEXT,
  confidence      REAL,
  ask             TEXT,
  path_suggestion TEXT,
  path_matched    INTEGER,
  source          TEXT CHECK (source IN ('photo','voice','text')),
  retry_count     INTEGER NOT NULL DEFAULT 0,
  next_retry_at   TEXT,
  last_error      TEXT,
  created_at      TEXT NOT NULL,
  updated_at      TEXT NOT NULL
)''',
  r'''INSERT INTO cards_new (
     id, status, needs_confirm, needs_organize, category_id, entity, path_ids, path_names,
     steps, transcript, desc_text, images, audio_path, vision_analyzed, tags, confidence,
     ask, path_suggestion, path_matched, source, retry_count, next_retry_at, last_error,
     created_at, updated_at)
   SELECT
     id, status, needs_confirm, needs_organize, category_id, entity, path_ids, path_names,
     steps, transcript, desc_text, images, audio_path, vision_analyzed, tags, confidence,
     ask, path_suggestion, path_matched, source, retry_count, next_retry_at, last_error,
     created_at, updated_at
   FROM cards''',
  r'''DROP TABLE cards''',
  r'''ALTER TABLE cards_new RENAME TO cards''',

  // cards 被 DROP 时这些索引与触发器会一起消失，必须原样重建
  r'''CREATE INDEX IF NOT EXISTS idx_cards_status_retry ON cards(status, next_retry_at)''',
  r'''CREATE INDEX IF NOT EXISTS idx_cards_category ON cards(category_id)''',
  r'''CREATE INDEX IF NOT EXISTS idx_cards_path ON cards(path_names)''',
  r'''CREATE INDEX IF NOT EXISTS idx_cards_updated ON cards(updated_at DESC)''',

  r'''CREATE TRIGGER IF NOT EXISTS cards_ai AFTER INSERT ON cards BEGIN
  INSERT INTO cards_fts(rowid, transcript, desc_text, entity, tags)
  VALUES (new.rowid, COALESCE(new.transcript,''), COALESCE(new.desc_text,''), COALESCE(new.entity,''), COALESCE(new.tags,''));
END''',

  r'''CREATE TRIGGER IF NOT EXISTS cards_ad AFTER DELETE ON cards BEGIN
  INSERT INTO cards_fts(cards_fts, rowid, transcript, desc_text, entity, tags)
  VALUES ('delete', old.rowid, COALESCE(old.transcript,''), COALESCE(old.desc_text,''), COALESCE(old.entity,''), COALESCE(old.tags,''));
END''',

  r'''CREATE TRIGGER IF NOT EXISTS cards_au AFTER UPDATE ON cards BEGIN
  INSERT INTO cards_fts(cards_fts, rowid, transcript, desc_text, entity, tags)
  VALUES ('delete', old.rowid, COALESCE(old.transcript,''), COALESCE(old.desc_text,''), COALESCE(old.entity,''), COALESCE(old.tags,''));
  INSERT INTO cards_fts(rowid, transcript, desc_text, entity, tags)
  VALUES (new.rowid, COALESCE(new.transcript,''), COALESCE(new.desc_text,''), COALESCE(new.entity,''), COALESCE(new.tags,''));
END''',

  // cards_fts 是外部内容表（content='cards'），重建 cards 后索引与新 rowid 全部对不上，
  // 必须整表重扫。漏掉这一步的表现是「一条都搜不到」，而且不报错。
  r'''INSERT INTO cards_fts(cards_fts) VALUES('rebuild')''',
];

/// v3：索引与 FTS 触发器的写放大修正。
///
/// 三件事，都不改表结构（SQLite 删列才需要重建）：
///
/// 1. `created_at` 是记忆流唯一的列表排序键，之前没有索引 ⇒ 每次列表都是
///    「全表扫描 + 临时排序」。补一个降序索引，`ORDER BY created_at DESC` 可直接走它。
/// 2. `idx_cards_updated` 没有任何查询用到（全仓只有 `ORDER BY created_at`），
///    却在每次 UPDATE 时维护 —— 纯写成本，删掉。
/// 3. `cards_au` 原来没有列限定，改状态 / 改位置 / 导入 upsert 都会把整行 4 个文本列
///    重新做 trigram 分词。限定成 `UPDATE OF` 后，只有文本真的变了才重建索引；
///    这是本版最大的一笔写入开销修正。
///
/// 注意：触发器必须先 DROP 再 CREATE，`CREATE TRIGGER IF NOT EXISTS` 不会替换旧定义。
const List<String> v3Statements = <String>[
  r'''CREATE INDEX IF NOT EXISTS idx_cards_created ON cards(created_at DESC)''',
  r'''DROP INDEX IF EXISTS idx_cards_updated''',

  r'''DROP TRIGGER IF EXISTS cards_au''',
  r'''CREATE TRIGGER cards_au AFTER UPDATE OF transcript, desc_text, entity, tags ON cards BEGIN
  INSERT INTO cards_fts(cards_fts, rowid, transcript, desc_text, entity, tags)
  VALUES ('delete', old.rowid, COALESCE(old.transcript,''), COALESCE(old.desc_text,''), COALESCE(old.entity,''), COALESCE(old.tags,''));
  INSERT INTO cards_fts(rowid, transcript, desc_text, entity, tags)
  VALUES (new.rowid, COALESCE(new.transcript,''), COALESCE(new.desc_text,''), COALESCE(new.entity,''), COALESCE(new.tags,''));
END''',
];

/// v4：保存每条录入的图片分析选择；旧卡片留空，继续使用原有默认值。
const List<String> v4Statements = <String>['ALTER TABLE cards ADD COLUMN vision_requested INTEGER'];

/// v5：卡片多轮补充对话与手动修改的系统记录。
const List<String> v5Statements = <String>[
  r'''CREATE TABLE IF NOT EXISTS card_messages (
  id         TEXT PRIMARY KEY,
  card_id    TEXT NOT NULL REFERENCES cards(id) ON DELETE CASCADE,
  role       TEXT NOT NULL CHECK (role IN ('user','assistant','system')),
  content    TEXT NOT NULL,
  meta       TEXT,
  created_at TEXT NOT NULL
)''',
  r'''CREATE INDEX IF NOT EXISTS idx_card_messages_card ON card_messages(card_id, created_at ASC)''',
];

/// v6：保存思考型模型在补充对话/初次整理中的思考过程与单轮 token 用量（折叠查看，不喂回下一轮）。
const List<String> v6Statements = <String>[
  'ALTER TABLE card_messages ADD COLUMN reasoning TEXT',
  'ALTER TABLE card_messages ADD COLUMN usage TEXT',
];

/// 预设分类，只在首次建库时写入，避免删掉的预设分类重启复活。
///
/// 分类不绑定结构类型 —— 三个预设与「东西 / 待办 / 流程」这三类日常记忆对应，
/// 但那只是名字与 Emoji 的暗示，不再有任何字段约束含义。用户可自由增删改。
const List<String> seedStatements = <String>[
  r'''INSERT OR IGNORE INTO categories (id, name, emoji, description, sort, is_preset) VALUES
  ('cat_item', '物品存取', NULL, '东西放在哪里的记录', 0, 1),
  ('cat_todo', '待买补货', NULL, '要做什么、该买什么', 1, 1),
  ('cat_procedure', '流程记录', NULL, '怎么做的步骤、流程与材料', 2, 1),
  ('cat_memo', '备忘事项', NULL, '出行提醒、日常琐事、待办与生活备忘', 3, 1)''',
];
