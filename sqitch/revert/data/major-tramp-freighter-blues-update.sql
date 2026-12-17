-- Revert ovid:data/major-tramp-freighter-blues-update to sqlite

BEGIN;

    DELETE FROM articles WHERE slug = 'major-tramp-freighter-blues-update' AND article_type_id = (SELECT article_type_id FROM article_types WHERE type = 'article');

COMMIT;
