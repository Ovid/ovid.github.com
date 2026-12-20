-- Revert ovid:data/four-ai-futures-every-cto-should-consider to sqlite

BEGIN;

    DELETE FROM articles WHERE slug = 'four-ai-futures-every-cto-should-consider' AND article_type_id = (SELECT article_type_id FROM article_types WHERE type = 'article');

COMMIT;
