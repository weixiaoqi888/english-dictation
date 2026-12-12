CREATE TABLE sources (
 id TEXT PRIMARY KEY NOT NULL, kind TEXT NOT NULL, name TEXT NOT NULL,
 url TEXT, entry_id TEXT, version TEXT, checksum TEXT,
 license_name TEXT, license_text TEXT, license_url TEXT, attribution TEXT, modifications TEXT,
 rights_status TEXT NOT NULL CHECK(rights_status IN ('unverified','verified','rejected')),
 retrieved_at INTEGER NOT NULL
);
CREATE TABLE words (
 id TEXT PRIMARY KEY NOT NULL,
 original_spelling TEXT NOT NULL CHECK(length(original_spelling)>0),
 word_key TEXT NOT NULL UNIQUE CHECK(length(word_key)>0),
 group_code TEXT NOT NULL DEFAULT 'A' CHECK(group_code IN ('A','B','C')),
 b_correct_streak INTEGER NOT NULL DEFAULT 0,
 created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
 spelling_source_id TEXT REFERENCES sources(id) ON DELETE RESTRICT,
 CHECK((group_code='B' AND b_correct_streak IN (0,1)) OR (group_code IN ('A','C') AND b_correct_streak=0))
);
CREATE INDEX words_group ON words(group_code,id);
CREATE TABLE word_content (
 id TEXT PRIMARY KEY NOT NULL, word_id TEXT NOT NULL REFERENCES words(id) ON DELETE RESTRICT,
 revision INTEGER NOT NULL CHECK(revision>0), created_at INTEGER NOT NULL,
 ipa TEXT, ipa_source_id TEXT REFERENCES sources(id) ON DELETE RESTRICT,
 ipa_review TEXT NOT NULL DEFAULT 'unverified' CHECK(ipa_review IN ('unverified','verified','rejected')),
 meaning TEXT, meaning_source_id TEXT REFERENCES sources(id) ON DELETE RESTRICT,
 meaning_review TEXT NOT NULL DEFAULT 'unverified' CHECK(meaning_review IN ('unverified','verified','rejected')),
 sentence TEXT, sentence_source_id TEXT REFERENCES sources(id) ON DELETE RESTRICT,
 sentence_review TEXT NOT NULL DEFAULT 'unverified' CHECK(sentence_review IN ('unverified','verified','rejected')),
 translation TEXT, translation_source_id TEXT REFERENCES sources(id) ON DELETE RESTRICT,
 translation_review TEXT NOT NULL DEFAULT 'unverified' CHECK(translation_review IN ('unverified','verified','rejected')),
 CHECK((ipa IS NULL)=(ipa_source_id IS NULL)),
 CHECK((meaning IS NULL)=(meaning_source_id IS NULL)),
 CHECK((sentence IS NULL)=(sentence_source_id IS NULL)),
 CHECK((translation IS NULL)=(translation_source_id IS NULL)),
 UNIQUE(word_id,revision), UNIQUE(id,word_id)
);
CREATE TABLE pronunciation_checks (
 id TEXT PRIMARY KEY NOT NULL, word_id TEXT NOT NULL REFERENCES words(id) ON DELETE RESTRICT,
 content_id TEXT, voice_identifier TEXT NOT NULL, os_version TEXT NOT NULL,
 target_text TEXT NOT NULL, ipa_target TEXT,
 review_status TEXT NOT NULL DEFAULT 'unverified' CHECK(review_status IN ('unverified','verified','rejected')),
 reviewed_at INTEGER, notes TEXT,
 FOREIGN KEY(content_id,word_id) REFERENCES word_content(id,word_id) ON DELETE RESTRICT,
 CHECK(review_status='unverified' OR reviewed_at IS NOT NULL)
);
CREATE TABLE sessions (
 id TEXT PRIMARY KEY NOT NULL,
 phase TEXT NOT NULL CHECK(phase IN ('answering','feedback','completed')),
 item_count INTEGER NOT NULL CHECK(item_count BETWEEN 1 AND 30),
 current_position INTEGER NOT NULL,
 rule_version INTEGER NOT NULL CHECK(rule_version>0),
 answer_version INTEGER NOT NULL CHECK(answer_version>0),
 created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, completed_at INTEGER,
 CHECK((phase IN ('answering','feedback') AND current_position>=0 AND current_position<item_count AND completed_at IS NULL)
    OR (phase='completed' AND current_position=item_count AND completed_at IS NOT NULL))
);
CREATE UNIQUE INDEX one_unfinished_session ON sessions((1)) WHERE phase IN ('answering','feedback');
CREATE TABLE session_items (
 session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE RESTRICT,
 position INTEGER NOT NULL CHECK(position BETWEEN 0 AND 29),
 word_id TEXT NOT NULL REFERENCES words(id) ON DELETE RESTRICT,
 spelling_snapshot TEXT NOT NULL, expected_key TEXT NOT NULL,
 group_at_selection TEXT NOT NULL CHECK(group_at_selection IN ('A','B','C')),
 content_id TEXT,
 PRIMARY KEY(session_id,position), UNIQUE(session_id,word_id),
 FOREIGN KEY(content_id,word_id) REFERENCES word_content(id,word_id) ON DELETE RESTRICT
);
CREATE INDEX items_word ON session_items(word_id);
CREATE TABLE answer_events (
 id TEXT PRIMARY KEY NOT NULL,
 session_id TEXT NOT NULL, position INTEGER NOT NULL,
 submission_id TEXT NOT NULL UNIQUE CHECK(length(submission_id)>0),
 raw_input TEXT NOT NULL CHECK(length(raw_input)>0),
 correct INTEGER NOT NULL CHECK(correct IN (0,1)), answered_at INTEGER NOT NULL,
 before_group TEXT NOT NULL CHECK(before_group IN ('A','B','C')),
 before_streak INTEGER NOT NULL,
 after_group TEXT NOT NULL CHECK(after_group IN ('A','B','C')),
 after_streak INTEGER NOT NULL,
 UNIQUE(session_id,position),
 FOREIGN KEY(session_id,position) REFERENCES session_items(session_id,position) ON DELETE RESTRICT,
 CHECK((before_group='B' AND before_streak IN (0,1)) OR (before_group IN ('A','C') AND before_streak=0)),
 CHECK((after_group='B' AND after_streak IN (0,1)) OR (after_group IN ('A','C') AND after_streak=0))
);
CREATE INDEX answers_time ON answer_events(answered_at);
CREATE TABLE schema_migrations (
 version INTEGER PRIMARY KEY NOT NULL CHECK(version>0), name TEXT NOT NULL,
 checksum TEXT NOT NULL, schema_hash TEXT NOT NULL, applied_at INTEGER NOT NULL
);
