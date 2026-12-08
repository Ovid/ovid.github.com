-- Revert ovid:data/how-to-build-an-ai-strategy-when-you-cant-predict-ai to sqlite

BEGIN;

    DELETE FROM articles WHERE slug = 'how-to-build-an-ai-strategy-when-you-cant-predict-ai' AND article_type_id = (SELECT article_type_id FROM article_types WHERE type = 'article');

COMMIT;
