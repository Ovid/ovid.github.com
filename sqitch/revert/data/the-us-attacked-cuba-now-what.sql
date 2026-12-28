-- Revert ovid:data/the-us-attacked-cuba-now-what to sqlite

BEGIN;

    DELETE FROM articles WHERE slug = 'the-us-attacked-cuba-now-what' AND article_type_id = (SELECT article_type_id FROM article_types WHERE type = 'blog');

COMMIT;
