-- Deploy ovid:data/four-ai-futures-every-cto-should-consider to sqlite

BEGIN;

    INSERT INTO articles (title, slug, description, article_type_id, sort_order)
         VALUES (
           'Four AI Futures Every CTO Should Consider',
           'four-ai-futures-every-cto-should-consider',
           'I simulated 2,000 possible AI futures and discovered how easily a company could get its predictions right and its decisions wrong.',
           (SELECT article_type_id FROM article_types WHERE type = 'article'),
           (SELECT max(sort_order) FROM articles) + 1 
         );

COMMIT;
