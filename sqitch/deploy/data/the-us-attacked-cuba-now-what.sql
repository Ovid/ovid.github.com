-- Deploy ovid:data/the-us-attacked-cuba-now-what to sqlite

BEGIN;

    INSERT INTO articles (title, slug, description, article_type_id, sort_order)
         VALUES (
           'The US Attacked Cuba. Now What?',
           'the-us-attacked-cuba-now-what',
           'If there is one thing history teaches us, it''s that regime change actually changes very little.',
           (SELECT article_type_id FROM article_types WHERE type = 'blog'),
           (SELECT max(sort_order) FROM articles) + 1 
         );

COMMIT;
