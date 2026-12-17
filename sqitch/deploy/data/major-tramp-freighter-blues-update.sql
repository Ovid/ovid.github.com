-- Deploy ovid:data/major-tramp-freighter-blues-update to sqlite

BEGIN;

    INSERT INTO articles (title, slug, description, article_type_id, sort_order)
         VALUES (
           'Major Tramp Freighter Blues Update!',
           'major-tramp-freighter-blues-update',
           'As part of my drive to show you can write production-quality code with AI, I''ve pushed the Tramp Freighter Blues game to about 150K LOC and added many new features.',
           (SELECT article_type_id FROM article_types WHERE type = 'article'),
           (SELECT max(sort_order) FROM articles) + 1 
         );

COMMIT;
