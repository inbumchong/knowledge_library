-- 지식 도서관 Postgres 스키마 초안 (2026-12-23)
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
  PRIMARY KEY (item_id, repository_id)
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

CREATE TABLE packet (
  packet_uuid        uuid PRIMARY KEY,
  packet_id          text NOT NULL UNIQUE,
  item_id            uuid NOT NULL REFERENCES knowledge_item,
  page_no            integer NOT NULL,            -- packet_id에서 숫자로 추출
  seq_no             integer NOT NULL,            -- packet_id에서 숫자로 추출
  packet_unit        text NOT NULL CHECK (packet_unit IN
                     ('document','appendix','toc','section','clause','caption','footnote')),
  text               text NOT NULL,               -- 지식화가 넘겨준 원문. 바꾸지 않는다
  pages              integer[] NOT NULL,
  ignorable          boolean NOT NULL DEFAULT false,
  parent_packet_uuid uuid REFERENCES packet DEFERRABLE INITIALLY DEFERRED,
  parent_basis       text NOT NULL DEFAULT 'none'
                     CHECK (parent_basis IN ('none','order','numbering','toc')),
  heading_path       text,                        -- 예: 3. 점검 > 3.2 주기
  UNIQUE (item_id, page_no, seq_no),
  CHECK (parent_packet_uuid IS NULL OR parent_basis <> 'none')
);
CREATE INDEX ix_packet_parent ON packet (parent_packet_uuid);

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
       p.pages, p.ignorable, p.parent_packet_uuid, p.parent_basis, p.heading_path
FROM packet p
LEFT JOIN packet_revision r ON r.packet_uuid = p.packet_uuid AND r.is_current;

-- 4. 관계 ----------------------------------------------------------------------
CREATE TABLE relation_type (
  code              text PRIMARY KEY,
  name              text NOT NULL,
  is_directed       boolean NOT NULL,
  auto_threshold    numeric(4,3),                 -- 이상이면 확인을 생략
  review_threshold  numeric(4,3),                 -- 이상이면 확인을 요청, 미만이면 후보로 보관
  CHECK (review_threshold <= auto_threshold)
);

CREATE TABLE relation (
  relation_id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  relation_type      text NOT NULL REFERENCES relation_type,
  source_item_id     uuid NOT NULL REFERENCES knowledge_item,
  source_packet_uuid uuid REFERENCES packet,
  target_item_id     uuid NOT NULL REFERENCES knowledge_item,
  target_packet_uuid uuid REFERENCES packet,
  origin             text NOT NULL CHECK (origin IN ('explicit','latent')),
  confidence         numeric(4,3) CHECK (confidence BETWEEN 0 AND 1),
  evidence           text,
  model_version      text,
  status             text NOT NULL CHECK (status IN
                     ('active','pending','candidate','rejected','disabled')),
  valid_from         timestamptz NOT NULL DEFAULT now(),
  valid_to           timestamptz,
  CHECK (origin = 'explicit' OR (confidence IS NOT NULL AND evidence IS NOT NULL)),
  CHECK (origin = 'latent' OR status IN ('active','disabled')),
  CHECK (source_item_id <> target_item_id
         OR source_packet_uuid IS DISTINCT FROM target_packet_uuid)
);
CREATE UNIQUE INDEX ux_relation_live ON relation (
  relation_type, source_item_id, target_item_id,
  COALESCE(source_packet_uuid, '00000000-0000-0000-0000-000000000000'),
  COALESCE(target_packet_uuid, '00000000-0000-0000-0000-000000000000')
) WHERE valid_to IS NULL;
CREATE INDEX ix_relation_source ON relation (source_item_id) WHERE status = 'active' AND valid_to IS NULL;
CREATE INDEX ix_relation_target ON relation (target_item_id) WHERE status = 'active' AND valid_to IS NULL;

-- 본문이 참조하지만 아직 적재되지 않은 문서
CREATE TABLE unresolved_reference (
  reference_id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  packet_uuid     uuid NOT NULL REFERENCES packet,
  reference_text  text NOT NULL,
  relation_id     bigint REFERENCES relation,     -- 연결되면 채운다
  created_at      timestamptz NOT NULL DEFAULT now()
);

-- 5. 변화관리 -------------------------------------------------------------------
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

-- 6. Milvus 동기화와 검색 기록 ---------------------------------------------------
CREATE TABLE index_outbox (
  outbox_id       bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  item_id         uuid NOT NULL REFERENCES knowledge_item,
  packet_uuid     uuid REFERENCES packet,         -- 비어 있으면 항목 전체를 다시 색인
  created_at      timestamptz NOT NULL DEFAULT now(),
  processed_at    timestamptz,
  attempts        integer NOT NULL DEFAULT 0,
  last_error      text
);
CREATE INDEX ix_outbox_waiting ON index_outbox (outbox_id) WHERE processed_at IS NULL;

CREATE TABLE search_log (
  search_id               uuid PRIMARY KEY,
  user_id                 text,
  agent_id                text,
  query                   text NOT NULL,
  connected_repository_ids text[] NOT NULL,
  widened                 boolean NOT NULL,       -- 전사 저장소까지 넓혔는지
  latency_ms              integer,
  created_at              timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE search_hit (
  search_id       uuid NOT NULL REFERENCES search_log ON DELETE CASCADE,
  rank            integer NOT NULL,
  item_id         uuid NOT NULL,
  packet_uuid     uuid,
  tier            smallint NOT NULL CHECK (tier IN (1,2)),
  via_relation_id bigint,                         -- 관계를 따라 찾았으면 채운다
  used_in_answer  boolean NOT NULL DEFAULT false,
  PRIMARY KEY (search_id, rank)
);

-- 7. 기본 값 --------------------------------------------------------------------
INSERT INTO item_type VALUES
  ('document','비정형 문서','repository'),
  ('note','노트','repository'),
  ('numbering_rule','채번 규칙','enterprise'),
  ('term','용어와 코드','enterprise'),
  ('table_guide','정형 테이블 설명서','enterprise');
INSERT INTO relation_type (code, name, is_directed) VALUES
  ('references','참조',true), ('similar','유사',false), ('conflicts','상충',false),
  ('precedes','업무의 선행',true), ('same_object','같은 객체를 다룸',false),
  ('defines','용어나 규칙을 정의',true);
COMMIT;
