CREATE TABLE library_metadata (
 singleton INTEGER PRIMARY KEY CHECK(singleton=1),
 library_id TEXT NOT NULL CHECK(length(library_id)=32),
 activation_id TEXT NOT NULL CHECK(length(activation_id)=32),
 data_revision INTEGER NOT NULL CHECK(typeof(data_revision)='integer' AND data_revision>=0)
);
INSERT INTO library_metadata VALUES(1,lower(hex(randomblob(16))),lower(hex(randomblob(16))),0);
CREATE TRIGGER protect_library_metadata_delete BEFORE DELETE ON library_metadata BEGIN
 SELECT RAISE(ABORT,'Library metadata cannot be deleted');
END;
CREATE TABLE import_batches (
 activation_id TEXT NOT NULL, request_id TEXT NOT NULL CHECK(length(request_id) BETWEEN 1 AND 256),
 library_id TEXT NOT NULL, schema_version INTEGER NOT NULL CHECK(schema_version=2),
 preview_revision INTEGER NOT NULL CHECK(preview_revision>=0),
 original_sha256 TEXT NOT NULL CHECK(length(original_sha256)=64),
 candidates_sha256 TEXT NOT NULL CHECK(length(candidates_sha256)=64),
 confirmation_sha256 TEXT NOT NULL CHECK(length(confirmation_sha256)=64),
 rule_version INTEGER NOT NULL CHECK(rule_version=1),
 input_count INTEGER NOT NULL CHECK(input_count>=0),
 duplicate_count INTEGER NOT NULL CHECK(duplicate_count>=0),
 invalid_count INTEGER NOT NULL CHECK(invalid_count>=0),
 pending_count INTEGER NOT NULL CHECK(pending_count>=0),
 ignored_count INTEGER NOT NULL CHECK(ignored_count>=0),
 inserted_count INTEGER NOT NULL CHECK(inserted_count>0),
 result_json TEXT NOT NULL, completed_at INTEGER NOT NULL,
 PRIMARY KEY(activation_id,request_id)
);
CREATE TRIGGER revision_words_insert AFTER INSERT ON words BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_words_update AFTER UPDATE ON words BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_words_delete AFTER DELETE ON words BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_sources_insert AFTER INSERT ON sources BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_sources_update AFTER UPDATE ON sources BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_sources_delete AFTER DELETE ON sources BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_word_content_insert AFTER INSERT ON word_content BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_word_content_update AFTER UPDATE ON word_content BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_word_content_delete AFTER DELETE ON word_content BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_pronunciation_checks_insert AFTER INSERT ON pronunciation_checks BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_pronunciation_checks_update AFTER UPDATE ON pronunciation_checks BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_pronunciation_checks_delete AFTER DELETE ON pronunciation_checks BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_sessions_insert AFTER INSERT ON sessions BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_sessions_update AFTER UPDATE ON sessions BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_sessions_delete AFTER DELETE ON sessions BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_session_items_insert AFTER INSERT ON session_items BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_session_items_update AFTER UPDATE ON session_items BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_session_items_delete AFTER DELETE ON session_items BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_answer_events_insert AFTER INSERT ON answer_events BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_answer_events_update AFTER UPDATE ON answer_events BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_answer_events_delete AFTER DELETE ON answer_events BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_import_batches_insert AFTER INSERT ON import_batches BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_import_batches_update AFTER UPDATE ON import_batches BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
CREATE TRIGGER revision_import_batches_delete AFTER DELETE ON import_batches BEGIN
 SELECT CASE WHEN (SELECT count(*) FROM library_metadata)!=1 THEN RAISE(ABORT,'Missing library metadata') END;
 SELECT CASE WHEN (SELECT data_revision FROM library_metadata WHERE singleton=1)>=9223372036854775807 THEN RAISE(ABORT,'Data revision overflow') END;
 UPDATE library_metadata SET data_revision=data_revision+1 WHERE singleton=1;
END;
