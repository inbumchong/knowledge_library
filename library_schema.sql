-- 지식 도서관 Postgres 스키마 v2 초안 (2026-12-23)
-- PostgreSQL 13 이상을 가정한다. 확장 기능에 의존하지 않는다.
BEGIN;
CREATE SCHEMA IF NOT EXISTS library;
SET LOCAL search_path = library;

-- 1. 포탈에서 동기화하는 사본 -------------------------------------------------
CREATE TABLE repository (
  repository_id   text PRIMARY KEY,
  name            text NOT NULL,
  is_active       boolean NOT NULL DEFAULT true,
  synced_at       timestamptz NOT NULL
);

CREATE TABLE repository_access (
  repository_id   text NOT NULL REFERENCES repository,
  principal_type  text NOT NULL CHECK (principal_type IN ('user','group','agent')),
  principal_id    text NOT NULL,
  role            text NOT NULL CHECK (role IN ('viewer','manager')),
  synced_at       timestamptz NOT NULL,
  PRIMARY KEY (repository_id, principal_type, principal_id, role)
);
CREATE INDEX ix_access_principal ON repository_access (principal_type, principal_id);

-- 전사 공통 지식 관리자는 저장소가 없으므로 따로 둔다.
CREATE TABLE enterprise_manager (
  user_id         text NOT NULL,
  item_type       text NOT NULL,
  PRIMARY KEY (user_id, item_type)
);

-- 2. 지식 항목: 모든 유형의 공통 틀 -------------------------------------------
CREATE TABLE item_type (
  code            text PRIMARY KEY,
  name            text NOT NULL,
  default_scope   text NOT NULL CHECK (default_scope IN ('repository','enterprise'))
);

CREATE TABLE knowledge_item (
  item_id          uuid PRIMARY KEY,
  root_item_id     uuid NOT NULL REFERENCES knowledge_item DEFERRABLE INITIALLY DEFERRED,
  version_no       integer NOT NULL CHECK (version_no >= 1),
  is_current       boolean NOT NULL,
  item_type        text NOT NULL REFERENCES item_type,
  scope            text NOT NULL CHECK (scope IN ('repository','enterprise')),
  title            text NOT NULL,
  content          text,                          -- 문서는 비우고 packet에 담는다
  attributes       jsonb NOT NULL DEFAULT '{}',   -- 유형별 추가 정보
  status           text NOT NULL DEFAULT 'active' CHECK (status IN ('active','retired')),
  metadata_allowed boolean NOT NULL DEFAULT false,
  created_by       text NOT NULL,
  created_at       timestamptz NOT NULL DEFAULT now(),
  updated_at       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (root_item_id, version_no),
  CHECK (item_type = 'document' OR content IS NOT NULL)
);
-- 한 지식의 최신본은 언제나 하나 이하다.
CREATE UNIQUE INDEX ux_item_current ON knowledge_item (root_item_id) WHERE is_current;
CREATE INDEX ix_item_type_current ON knowledge_item (item_type) WHERE is_current;

CREATE TABLE item_repository (
  item_id         uuid NOT NULL REFERENCES knowledge_item,
  repository_id   text NOT NULL REFERENCES repository,
  is_primary      boolean NOT NULL DEFAULT false, -- 처음 등록된 저장소
  added_by_task   text,
  added_at        timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (item_id, repository_id)           -- taxonomy 분류가 이 키를 참조한다
);
CREATE UNIQUE INDEX ux_item_primary_repo ON item_repository (item_id) WHERE is_primary;
CREATE INDEX ix_item_repo_repo ON item_repository (repository_id, item_id);

-- 3. 문서와 Packet ------------------------------------------------------------
CREATE TABLE document (
  item_id              uuid PRIMARY KEY REFERENCES knowledge_item,
  document_id          text NOT NULL UNIQUE,
  original_document_id text NOT NULL,             -- 최초 문서는 자기 자신을 가리킨다
  document_version     text NOT NULL,
  is_revision          boolean NOT NULL,
  file_hash            text NOT NULL,
  file_name            text NOT NULL,
  file_uri             text NOT NULL,
  page_count           integer
);
CREATE INDEX ix_document_original ON document (original_document_id);
CREATE INDEX ix_document_hash ON document (file_hash);

CREATE TABLE document_ingest (
  task_id          text PRIMARY KEY,              -- 같은 Task를 두 번 받아도 한 번만 처리
  job_id           text NOT NULL,
  document_id      text NOT NULL,
  item_id          uuid REFERENCES knowledge_item,
  repository_ids   text[] NOT NULL CHECK (cardinality(repository_ids) > 0),
  metadata_allowed boolean NOT NULL,
  result           text NOT NULL DEFAULT 'received'
                   CHECK (result IN ('received','loaded','revised','duplicate','failed')),
  error            text,
  received_at      timestamptz NOT NULL DEFAULT now(),
  finished_at      timestamptz
);
CREATE INDEX ix_ingest_item ON document_ingest (item_id);
CREATE INDEX ix_ingest_job ON document_ingest (job_id);

-- 문서의 요약 정보. 분류, 관계 후보 찾기, 유사 문서 판정에 함께 쓴다.
CREATE TABLE document_profile (
  item_id         uuid PRIMARY KEY REFERENCES document,
  summary         text NOT NULL,
  key_terms       text[] NOT NULL DEFAULT '{}',
  model_version   text NOT NULL,
  created_at      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ix_profile_terms ON document_profile USING gin (key_terms);

CREATE TABLE packet (
  packet_uuid        uuid PRIMARY KEY,
  packet_id          text NOT NULL UNIQUE,
  item_id            uuid NOT NULL REFERENCES document,
  page_no            integer NOT NULL,            -- packet_id에서 숫자로 추출
  seq_no             integer NOT NULL,            -- packet_id에서 숫자로 추출
  packet_unit        text NOT NULL CHECK (packet_unit IN
                     ('document','appendix','toc','section','clause','caption','footnote')),
  text               text NOT NULL,               -- 지식화가 넘겨준 원문. 바꾸지 않는다
  text_hash          text GENERATED ALWAYS AS (md5(regexp_replace(text, '\s+', '', 'g'))) STORED,
  pages              integer[] NOT NULL,
  ignorable          boolean NOT NULL DEFAULT false,
  heading_path       text,                        -- structural 관계로 계산한 값
  UNIQUE (item_id, page_no, seq_no),
  UNIQUE (packet_uuid, item_id)
);
CREATE INDEX ix_packet_text_hash ON packet (text_hash) WHERE NOT ignorable;

-- 지식화가 넘겨준 관계 이름의 목록. 처음 보는 이름은 적재할 때 자동으로 등록한다.
CREATE TABLE packet_relation_name (
  category        text NOT NULL CHECK (category IN ('structural','semantic')),
  name            text NOT NULL,
  usage_role      text NOT NULL DEFAULT 'other'   -- 상위 절과 앞뒤를 찾을 때만 지정
                  CHECK (usage_role IN ('source_is_parent','target_is_parent','source_is_before','target_is_before','other')),
  first_seen_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (category, name),
  CHECK (category = 'structural' OR usage_role = 'other')
);

-- 한 문서 안의 Packet 관계. 지식화가 넘겨준 그대로 저장한다.
CREATE TABLE packet_relation (
  item_id            uuid NOT NULL,
  source_packet_uuid uuid NOT NULL,
  category           text NOT NULL,
  name               text NOT NULL,
  target_packet_uuid uuid NOT NULL,
  PRIMARY KEY (source_packet_uuid, category, name, target_packet_uuid),
  FOREIGN KEY (source_packet_uuid, item_id) REFERENCES packet (packet_uuid, item_id),
  FOREIGN KEY (target_packet_uuid, item_id) REFERENCES packet (packet_uuid, item_id),
  FOREIGN KEY (category, name) REFERENCES packet_relation_name,
  CHECK (source_packet_uuid <> target_packet_uuid)
);
CREATE INDEX ix_packet_relation_target ON packet_relation (target_packet_uuid);
CREATE INDEX ix_packet_relation_item ON packet_relation (item_id);

-- 문서 안의 트리. usage_role을 지정한 structural 관계만 상위와 하위로 읽는다.
CREATE VIEW packet_parent AS
SELECT r.item_id,
       CASE n.usage_role WHEN 'source_is_parent' THEN r.target_packet_uuid ELSE r.source_packet_uuid END AS packet_uuid,
       CASE n.usage_role WHEN 'source_is_parent' THEN r.source_packet_uuid ELSE r.target_packet_uuid END AS parent_packet_uuid
FROM packet_relation r
JOIN packet_relation_name n USING (category, name)
WHERE n.usage_role IN ('source_is_parent','target_is_parent');

-- 하위 Packet이 있는 절의 요약. LLM이 트리를 읽으며 볼 절을 고를 때만 쓰고, 답변에는 원문을 쓴다.
CREATE TABLE section_summary (
  packet_uuid     uuid PRIMARY KEY,
  item_id         uuid NOT NULL,
  summary         text NOT NULL,
  source_hash     text NOT NULL,                  -- 절과 모든 하위 Packet의 현재 본문으로 만든 해시
  model_version   text NOT NULL,
  created_at      timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (packet_uuid, item_id) REFERENCES packet (packet_uuid, item_id)
);
CREATE INDEX ix_section_summary_item ON section_summary (item_id);
CREATE INDEX ix_section_summary_hash ON section_summary (source_hash);

-- 자연어 수정으로 바뀐 본문. 원문은 packet.text에 남는다.
CREATE TABLE packet_revision (
  packet_uuid     uuid NOT NULL REFERENCES packet,
  revision_no     integer NOT NULL,
  text            text NOT NULL,
  is_current      boolean NOT NULL,
  request_id      bigint NOT NULL,
  created_at      timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (packet_uuid, revision_no)
);
CREATE UNIQUE INDEX ux_packet_revision_current ON packet_revision (packet_uuid) WHERE is_current;

CREATE VIEW packet_current AS
SELECT p.packet_uuid, p.packet_id, p.item_id, p.page_no, p.seq_no, p.packet_unit,
       COALESCE(r.text, p.text) AS text, r.packet_uuid IS NOT NULL AS is_edited,
       p.pages, p.ignorable, p.heading_path
FROM packet p
LEFT JOIN packet_revision r ON r.packet_uuid = p.packet_uuid AND r.is_current;

-- 4. 객체와 별칭 --------------------------------------------------------------
-- 지식이 다루는 자산, Device, 시스템, 조직 등. 표기가 달라도 같은 대상이면 객체 하나로 모은다.
CREATE TABLE entity (
  entity_id          uuid PRIMARY KEY,
  name               text NOT NULL,               -- 대표 이름
  entity_type        text NOT NULL,               -- 종류를 미리 정하지 않는다
  description        text,
  definition_item_id uuid REFERENCES knowledge_item, -- 이 객체를 정의한 용어나 규칙
  merged_into_id     uuid REFERENCES entity,      -- 합쳐졌으면 최종 객체를 바로 가리킨다. 비우면 다시 나뉜다
  created_at         timestamptz NOT NULL DEFAULT now(),
  CHECK (merged_into_id <> entity_id)
);
CREATE INDEX ix_entity_merged ON entity (merged_into_id) WHERE merged_into_id IS NOT NULL;

-- 같은 별칭이 서로 다른 객체를 뜻할 수 있으므로 별칭만으로 객체를 정하지 않는다.
CREATE TABLE entity_alias (
  entity_id       uuid NOT NULL REFERENCES entity,
  alias           text NOT NULL,                  -- 적힌 그대로
  alias_key       text GENERATED ALWAYS AS (lower(regexp_replace(alias, '[\s_-]+', '', 'g'))) STORED, -- 후보를 찾을 때만 쓴다
  source          text NOT NULL CHECK (source IN ('document','note','term','manual')),
  first_item_id   uuid REFERENCES knowledge_item, -- 처음 나온 지식
  created_at      timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (entity_id, alias)
);
CREATE INDEX ix_alias_key ON entity_alias (alias_key);

-- 지식과 객체의 연결. Packet 단위로는 뽑지 않는다. 합쳐진 뒤에도 처음 연결한 객체를 그대로 둔다.
CREATE TABLE item_entity (
  item_id         uuid NOT NULL REFERENCES knowledge_item,
  entity_id       uuid NOT NULL REFERENCES entity,
  is_main         boolean NOT NULL DEFAULT false, -- 지식의 주된 대상인지, 언급만 하는지
  model_version   text NOT NULL,
  PRIMARY KEY (item_id, entity_id)
);
CREATE INDEX ix_item_entity_entity ON item_entity (entity_id, item_id);

-- 같은 대상인지 판정한 결과. 반려한 쌍도 남겨 다시 제안하지 않는다.
CREATE TABLE entity_match (
  entity_id_a     uuid NOT NULL REFERENCES entity,
  entity_id_b     uuid NOT NULL REFERENCES entity,
  confidence      numeric(4,3) NOT NULL CHECK (confidence BETWEEN 0 AND 1),
  reason          text NOT NULL,
  status          text NOT NULL CHECK (status IN ('merged','candidate','rejected')),
  model_version   text NOT NULL,
  decided_at      timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (entity_id_a, entity_id_b),
  CHECK (entity_id_a < entity_id_b)
);
CREATE INDEX ix_entity_match_b ON entity_match (entity_id_b);

-- 합쳐진 객체를 최종 객체로 바꿔 보여 준다. 조회에는 이 뷰를 쓴다.
CREATE VIEW item_entity_resolved AS
SELECT ie.item_id, COALESCE(e.merged_into_id, e.entity_id) AS entity_id, bool_or(ie.is_main) AS is_main
FROM item_entity ie JOIN entity e USING (entity_id)
GROUP BY 1, 2;

-- 5. 지식 사이의 관계: 도서관이 찾아낸다 ---------------------------------------
CREATE TABLE relation_type (
  code              text PRIMARY KEY,
  name              text NOT NULL,
  is_directed       boolean NOT NULL,
  auto_threshold    numeric(4,3),                 -- 이상이면 확인을 생략
  review_threshold  numeric(4,3),                 -- 이상이면 확인을 요청. 경계값이 없으면 후보로만 보관
  CHECK (review_threshold <= auto_threshold)
);

-- 방향이 없는 유형은 item_id가 작은 쪽을 source에 담아 같은 쌍이 두 번 들어가지 않게 한다.
CREATE TABLE relation (
  relation_id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  relation_type      text NOT NULL REFERENCES relation_type,
  source_item_id     uuid NOT NULL REFERENCES knowledge_item,
  target_item_id     uuid NOT NULL REFERENCES knowledge_item,
  origin             text NOT NULL CHECK (origin IN ('explicit','latent')),
  confidence         numeric(4,3) CHECK (confidence BETWEEN 0 AND 1),
  reason             text,                        -- 왜 이어지는지
  model_version      text,
  status             text NOT NULL CHECK (status IN
                     ('active','pending','candidate','rejected','disabled')),
  valid_from         timestamptz NOT NULL DEFAULT now(),
  valid_to           timestamptz,
  CHECK (origin = 'explicit' OR (confidence IS NOT NULL AND reason IS NOT NULL)),
  CHECK (origin = 'latent' OR status IN ('active','disabled')),
  CHECK (source_item_id <> target_item_id)
);
CREATE UNIQUE INDEX ux_relation_live ON relation (relation_type, source_item_id, target_item_id) WHERE valid_to IS NULL;
CREATE INDEX ix_relation_source ON relation (source_item_id) WHERE status = 'active' AND valid_to IS NULL;
CREATE INDEX ix_relation_target ON relation (target_item_id) WHERE status = 'active' AND valid_to IS NULL;

-- 관계의 근거가 된 양쪽 Packet. 개정 때 이 Packet이 그대로면 관계를 다시 판정하지 않는다.
CREATE TABLE relation_evidence (
  evidence_id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  relation_id        bigint NOT NULL REFERENCES relation ON DELETE CASCADE,
  source_packet_uuid uuid REFERENCES packet,
  target_packet_uuid uuid REFERENCES packet,      -- 노트나 규칙이 상대면 비운다
  CHECK (source_packet_uuid IS NOT NULL OR target_packet_uuid IS NOT NULL)
);
CREATE INDEX ix_evidence_relation ON relation_evidence (relation_id);

-- 본문이 참조하지만 아직 적재되지 않은 문서
CREATE TABLE unresolved_reference (
  reference_id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  packet_uuid     uuid NOT NULL REFERENCES packet,
  reference_text  text NOT NULL,
  relation_id     bigint REFERENCES relation,     -- 연결되면 채운다
  created_at      timestamptz NOT NULL DEFAULT now()
);

-- 6. 유사 문서와 중복 문서 ------------------------------------------------------
-- 내용이 같고 형식만 다른 문서의 묶음. 대표 문서는 검색할 때 요청자가 볼 수 있는 것 중에서 고른다.
CREATE TABLE document_group (
  group_id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  created_at      timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE document_group_member (
  item_id         uuid PRIMARY KEY REFERENCES document, -- 문서 하나는 묶음 하나에만 속한다
  group_id        bigint NOT NULL REFERENCES document_group,
  similarity      numeric(4,3) NOT NULL CHECK (similarity BETWEEN 0 AND 1),
  added_at        timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ix_group_member_group ON document_group_member (group_id);

-- 묶지 않고 기록만 하는 문서 쌍
CREATE TABLE document_overlap (
  item_id_a       uuid NOT NULL REFERENCES document,
  item_id_b       uuid NOT NULL REFERENCES document,
  kind            text NOT NULL CHECK (kind IN ('similar','partial')),
  ratio_a         numeric(4,3) NOT NULL CHECK (ratio_a BETWEEN 0 AND 1), -- a에서 겹치는 비율
  ratio_b         numeric(4,3) NOT NULL CHECK (ratio_b BETWEEN 0 AND 1),
  matched_packets jsonb NOT NULL DEFAULT '[]',    -- 겹치는 Packet 쌍의 일부
  detected_at     timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (item_id_a, item_id_b),
  CHECK (item_id_a < item_id_b)
);
CREATE INDEX ix_overlap_b ON document_overlap (item_id_b);

-- 7. Semantic taxonomy: 저장소마다 동적으로 만든다 --------------------------------
CREATE TABLE taxonomy_setting (
  repository_id   text PRIMARY KEY REFERENCES repository,
  search_mode     text NOT NULL DEFAULT 'hybrid' CHECK (search_mode IN ('hybrid','taxonomy_only')),
  max_depth       smallint NOT NULL DEFAULT 4 CHECK (max_depth BETWEEN 1 AND 8),
  max_assignments smallint NOT NULL DEFAULT 3 CHECK (max_assignments >= 1),
  assign_threshold numeric(4,3) NOT NULL DEFAULT 0.600 CHECK (assign_threshold BETWEEN 0 AND 1)
);

CREATE TABLE taxonomy_run (
  run_id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  repository_id   text NOT NULL REFERENCES repository,
  kind            text NOT NULL CHECK (kind IN ('initial','branch_rebuild','full_rebuild')),
  branch_node_id  uuid,                           -- 재구성한 가지
  trigger_reason  text NOT NULL CHECK (trigger_reason IN ('initial','misfit','too_large','search_signal','manual')),
  status          text NOT NULL DEFAULT 'building' CHECK (status IN ('building','applied','discarded','failed')),
  metrics         jsonb NOT NULL DEFAULT '{}',    -- 재구성 전후의 품질
  model_version   text NOT NULL,
  started_at      timestamptz NOT NULL DEFAULT now(),
  finished_at     timestamptz,
  CHECK (kind <> 'branch_rebuild' OR branch_node_id IS NOT NULL)
);
-- 한 저장소의 재구성은 한 번에 하나만 한다.
CREATE UNIQUE INDEX ux_run_building ON taxonomy_run (repository_id) WHERE status = 'building';

CREATE TABLE taxonomy_node (
  node_id          uuid PRIMARY KEY,
  repository_id    text NOT NULL REFERENCES repository,
  parent_node_id   uuid,
  name             text NOT NULL,                 -- 내부용. 유저와 에이전트에게 돌려주지 않는다
  description      text NOT NULL,                 -- 무엇이 들어가고 무엇이 들어가지 않는지
  depth            smallint NOT NULL CHECK (depth >= 0),
  status           text NOT NULL CHECK (status IN ('draft','active','retired')),
  created_by_run   bigint NOT NULL REFERENCES taxonomy_run,
  retired_by_run   bigint REFERENCES taxonomy_run,
  replaced_by_node_id uuid REFERENCES taxonomy_node,
  UNIQUE (node_id, repository_id),
  FOREIGN KEY (parent_node_id, repository_id) REFERENCES taxonomy_node (node_id, repository_id),
  CHECK ((parent_node_id IS NULL) = (depth = 0)),
  CHECK ((status = 'retired') = (retired_by_run IS NOT NULL))
);
ALTER TABLE taxonomy_run ADD FOREIGN KEY (branch_node_id, repository_id) REFERENCES taxonomy_node (node_id, repository_id);
CREATE UNIQUE INDEX ux_taxonomy_root ON taxonomy_node (repository_id) WHERE parent_node_id IS NULL AND status = 'active';
CREATE UNIQUE INDEX ux_taxonomy_sibling ON taxonomy_node (parent_node_id, name) WHERE status = 'active';

-- 분류를 설명하는 용어. 노트에서 온 용어는 그 노트를 함께 가리킨다.
CREATE TABLE taxonomy_node_term (
  node_id         uuid NOT NULL REFERENCES taxonomy_node,
  term            text NOT NULL,
  source          text NOT NULL CHECK (source IN ('document','note')),
  note_item_id    uuid REFERENCES knowledge_item,
  PRIMARY KEY (node_id, term, source),
  CHECK ((source = 'note') = (note_item_id IS NOT NULL))
);

-- 문서와 분류의 연결. 문서 하나가 여러 분류에 속할 수 있다.
CREATE TABLE document_taxonomy (
  item_id         uuid NOT NULL REFERENCES document,
  node_id         uuid NOT NULL,
  repository_id   text NOT NULL,
  score           numeric(4,3) NOT NULL CHECK (score BETWEEN 0 AND 1),
  assigned_by_run bigint REFERENCES taxonomy_run, -- 재구성이 아니라 신규 적재로 분류했으면 비운다
  assigned_at     timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (item_id, node_id),
  FOREIGN KEY (node_id, repository_id) REFERENCES taxonomy_node (node_id, repository_id),
  -- 저장소에서 빠진 문서는 그 저장소의 분류에서도 빠진다.
  FOREIGN KEY (item_id, repository_id) REFERENCES item_repository (item_id, repository_id) ON DELETE CASCADE
);
CREATE INDEX ix_document_taxonomy_node ON document_taxonomy (node_id, item_id);
CREATE INDEX ix_document_taxonomy_repo ON document_taxonomy (item_id, repository_id);

-- 어느 분류에도 맞지 않은 문서. 쌓이면 그 가지를 재구성한다.
CREATE TABLE taxonomy_misfit (
  item_id         uuid NOT NULL,
  repository_id   text NOT NULL,
  nearest_node_id uuid NOT NULL,
  best_score      numeric(4,3) NOT NULL CHECK (best_score BETWEEN 0 AND 1),
  resolved_by_run bigint REFERENCES taxonomy_run,
  created_at      timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (item_id, repository_id),
  FOREIGN KEY (item_id, repository_id) REFERENCES item_repository (item_id, repository_id) ON DELETE CASCADE,
  FOREIGN KEY (nearest_node_id, repository_id) REFERENCES taxonomy_node (node_id, repository_id)
);
CREATE INDEX ix_misfit_open ON taxonomy_misfit (nearest_node_id) WHERE resolved_by_run IS NULL;

-- 검색 요청에서 얻은 신호. 분류를 나누거나 합칠지 판단할 때만 쓴다.
CREATE TABLE taxonomy_node_usage (
  node_id         uuid NOT NULL REFERENCES taxonomy_node,
  usage_date      date NOT NULL,
  visits          integer NOT NULL DEFAULT 0,     -- 탐색이 이 분류로 들어온 횟수
  used_in_answer  integer NOT NULL DEFAULT 0,     -- 이 분류에서 찾은 문서가 답변에 쓰인 횟수
  dead_ends       integer NOT NULL DEFAULT 0,     -- 들어왔지만 쓸 문서가 없던 횟수
  PRIMARY KEY (node_id, usage_date)
);

-- 전사 연결: 서로 다른 저장소의 비슷한 분류를 잇는다.
CREATE TABLE taxonomy_node_link (
  node_id_a       uuid NOT NULL,
  repository_id_a text NOT NULL,
  node_id_b       uuid NOT NULL,
  repository_id_b text NOT NULL,
  similarity      numeric(4,3) NOT NULL CHECK (similarity BETWEEN 0 AND 1),
  model_version   text NOT NULL,
  created_at      timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (node_id_a, node_id_b),
  FOREIGN KEY (node_id_a, repository_id_a) REFERENCES taxonomy_node (node_id, repository_id),
  FOREIGN KEY (node_id_b, repository_id_b) REFERENCES taxonomy_node (node_id, repository_id),
  CHECK (node_id_a < node_id_b),
  CHECK (repository_id_a <> repository_id_b)
);
CREATE INDEX ix_node_link_b ON taxonomy_node_link (node_id_b);

-- 8. 정형 테이블 -----------------------------------------------------------------
CREATE TABLE data_table (
  item_id         uuid PRIMARY KEY REFERENCES knowledge_item,
  data_kind       text NOT NULL CHECK (data_kind IN ('live','reference')), -- 계속 바뀌는 데이터, 기준 정보
  source_system   text NOT NULL,
  source_location text NOT NULL,
  refresh_cycle   text,
  owner           text,
  last_synced_at  timestamptz,                    -- 기준 정보의 행을 마지막으로 맞춘 시각
  UNIQUE (item_id, data_kind)
);
CREATE TABLE data_table_column (
  item_id         uuid NOT NULL REFERENCES data_table,
  column_name     text NOT NULL,
  ordinal         integer NOT NULL,
  label           text NOT NULL,
  description     text,
  data_type       text NOT NULL,
  unit            text,
  is_key          boolean NOT NULL DEFAULT false,
  meaning_item_id uuid REFERENCES knowledge_item, -- 용어나 코드 체계, 채번 규칙
  PRIMARY KEY (item_id, column_name),
  UNIQUE (item_id, ordinal)
);
-- 기준 정보만 행을 지식으로 담는다. 계속 바뀌는 데이터의 행은 DB가 막는다.
CREATE TABLE reference_row (
  row_id          uuid PRIMARY KEY,
  item_id         uuid NOT NULL,
  data_kind       text NOT NULL DEFAULT 'reference' CHECK (data_kind = 'reference'),
  row_key         text NOT NULL,
  row_values      jsonb NOT NULL,
  row_hash        text NOT NULL,
  valid_from      timestamptz NOT NULL DEFAULT now(),
  valid_to        timestamptz,
  FOREIGN KEY (item_id, data_kind) REFERENCES data_table (item_id, data_kind)
);
CREATE UNIQUE INDEX ux_reference_row_current ON reference_row (item_id, row_key) WHERE valid_to IS NULL;

-- 9. 변화관리 -------------------------------------------------------------------
CREATE TABLE change_request (
  request_id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  kind            text NOT NULL CHECK (kind IN ('edit','relation_review','edit_carryover','note_check')),
  item_id         uuid NOT NULL REFERENCES knowledge_item,
  packet_uuid     uuid REFERENCES packet,
  relation_id     bigint REFERENCES relation,
  repository_id   text REFERENCES repository,     -- 승인할 저장소. 전사 지식은 비운다
  before_text     text,
  after_text      text,
  reason          text,
  requested_by    text NOT NULL,
  status          text NOT NULL DEFAULT 'pending'
                  CHECK (status IN ('pending','approved','rejected','expired')),
  decided_by      text,
  decided_at      timestamptz,
  created_at      timestamptz NOT NULL DEFAULT now(),
  CHECK (kind <> 'edit' OR after_text IS NOT NULL),
  CHECK (kind <> 'relation_review' OR relation_id IS NOT NULL),
  CHECK (status NOT IN ('approved','rejected') OR (decided_by IS NOT NULL AND decided_at IS NOT NULL))
);
CREATE INDEX ix_request_queue ON change_request (repository_id, created_at) WHERE status = 'pending';
ALTER TABLE packet_revision ADD FOREIGN KEY (request_id) REFERENCES change_request;

CREATE TABLE change_log (
  log_id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  entity_type     text NOT NULL,
  entity_id       text NOT NULL,
  action          text NOT NULL,
  detail          jsonb NOT NULL DEFAULT '{}',
  actor           text NOT NULL,
  created_at      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ix_change_log_entity ON change_log (entity_type, entity_id, created_at);

-- 10. Milvus 동기화와 검색 기록 ---------------------------------------------------
CREATE TABLE index_outbox (
  outbox_id       bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  item_id         uuid REFERENCES knowledge_item,
  packet_uuid     uuid REFERENCES packet,
  row_id          uuid REFERENCES reference_row,  -- Packet과 행이 모두 비어 있으면 항목 전체를 다시 색인
  node_id         uuid REFERENCES taxonomy_node,  -- 분류를 색인할 때만 채운다
  entity_id       uuid REFERENCES entity,         -- 객체를 색인할 때만 채운다
  created_at      timestamptz NOT NULL DEFAULT now(),
  processed_at    timestamptz,
  attempts        integer NOT NULL DEFAULT 0,
  last_error      text,
  CHECK (num_nonnulls(item_id, node_id, entity_id) = 1),
  CHECK (item_id IS NOT NULL OR (packet_uuid IS NULL AND row_id IS NULL)),
  CHECK (packet_uuid IS NULL OR row_id IS NULL)
);
CREATE INDEX ix_outbox_waiting ON index_outbox (outbox_id) WHERE processed_at IS NULL;

CREATE TABLE search_log (
  search_id               uuid PRIMARY KEY,
  user_id                 text,
  agent_id                text,
  query                   text NOT NULL,
  connected_repository_ids text[] NOT NULL,
  widened                 boolean NOT NULL,       -- 전사 저장소까지 넓혔는지
  feedback_ratio          numeric(4,3) NOT NULL DEFAULT 0, -- 이 검색에 적용한 평가 반영 비율
  latency_ms              integer,
  created_at              timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE search_hit (
  search_id       uuid NOT NULL REFERENCES search_log ON DELETE CASCADE,
  rank            integer NOT NULL,
  item_id         uuid NOT NULL,
  packet_uuid     uuid,
  row_id          uuid,
  tier            smallint NOT NULL CHECK (tier IN (1,2)),
  found_by        text[] NOT NULL CHECK (cardinality(found_by) > 0 AND
                  found_by <@ ARRAY['vector','keyword','taxonomy','entity','relation']),
  relevance       numeric(6,5) CHECK (relevance BETWEEN 0 AND 1), -- 평가를 반영하기 전의 관련도
  via_relation_id bigint,                         -- 관계를 따라 찾았으면 채운다
  used_in_answer  boolean NOT NULL DEFAULT false,
  PRIMARY KEY (search_id, rank)
);

-- 11. 답변 평가 ------------------------------------------------------------------
CREATE TABLE answer_feedback (
  feedback_id     bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  search_id       uuid NOT NULL REFERENCES search_log ON DELETE CASCADE,
  rater_id        text NOT NULL,                  -- 평가한 유저
  rating          smallint NOT NULL CHECK (rating IN (-1,1)),
  reason          text CHECK (reason IN ('incorrect','outdated','irrelevant','missing','other')),
  comment         text,
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (search_id, rater_id),                   -- 다시 평가하면 고쳐 쓴다
  CHECK (rating = -1 OR reason IS NULL)
);

-- 답변의 근거로 쓰인 지식에 평가를 나눠 준 결과. 한 사람은 지식 하나에 한 표만 갖는다.
-- 검색 기록을 지워도 남는다.
CREATE TABLE knowledge_vote (
  vote_id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  item_id         uuid NOT NULL REFERENCES knowledge_item,
  packet_uuid     uuid,                           -- 문서가 아닌 지식은 비운다
  rater_id        text NOT NULL,
  rating          smallint NOT NULL CHECK (rating IN (-1,1)),
  share           numeric(4,3) NOT NULL CHECK (share > 0 AND share <= 1), -- 근거가 n개면 1/n
  updated_at      timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (packet_uuid, item_id) REFERENCES packet (packet_uuid, item_id)
);
CREATE UNIQUE INDEX ux_vote_packet ON knowledge_vote (packet_uuid, rater_id) WHERE packet_uuid IS NOT NULL;
CREATE UNIQUE INDEX ux_vote_item ON knowledge_vote (item_id, rater_id) WHERE packet_uuid IS NULL;

-- 전체에 하나만 두는 순위 설정
CREATE TABLE ranking_setting (
  setting_id      smallint PRIMARY KEY DEFAULT 1 CHECK (setting_id = 1),
  feedback_ratio  numeric(4,3) NOT NULL DEFAULT 0 CHECK (feedback_ratio BETWEEN 0 AND 0.5), -- 0이면 순위에 반영하지 않는다
  prior_votes     numeric(6,2) NOT NULL DEFAULT 5 CHECK (prior_votes > 0),  -- 클수록 평가 몇 건으로는 덜 움직인다
  updated_by      text NOT NULL,
  updated_at      timestamptz NOT NULL DEFAULT now()
);

-- 평가가 없으면 0.5이고, 좋은 평가가 쌓이면 1에, 나쁜 평가가 쌓이면 0에 가까워진다.
CREATE VIEW knowledge_weight AS
SELECT v.item_id, v.packet_uuid,
       COALESCE(sum(v.share) FILTER (WHERE v.rating = 1), 0) AS good,
       COALESCE(sum(v.share) FILTER (WHERE v.rating = -1), 0) AS bad,
       (COALESCE(sum(v.share) FILTER (WHERE v.rating = 1), 0) + s.prior_votes)
         / (sum(v.share) + 2 * s.prior_votes) AS weight
FROM knowledge_vote v CROSS JOIN ranking_setting s
GROUP BY v.item_id, v.packet_uuid, s.prior_votes;

-- 12. 기본 값 --------------------------------------------------------------------
INSERT INTO item_type VALUES
  ('document','비정형 문서','repository'),
  ('note','노트','repository'),
  ('numbering_rule','채번 규칙','enterprise'),
  ('term','용어와 코드','enterprise'),
  ('data_table','정형 테이블','enterprise');
INSERT INTO relation_type (code, name, is_directed) VALUES
  ('references','참조',true), ('governs','상위 규정과 하위 지침',true),
  ('precedes','업무의 선행',true), ('conflicts','상충',false),
  ('defines','용어나 규칙을 정의',true);
INSERT INTO ranking_setting (updated_by) VALUES ('system');
COMMIT;
