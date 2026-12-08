-- Deploy ovid:data/how-to-build-an-ai-strategy-when-you-cant-predict-ai to sqlite

BEGIN;

    INSERT INTO articles (title, slug, description, article_type_id, sort_order)
         VALUES (
           'How to Build an AI Strategy When You Can''t Predict AI',
           'how-to-build-an-ai-strategy-when-you-cant-predict-ai',
           'Unless your name is Ray Kurzweil, fortune-telling is a fool''s game. But long-term planning for an uncertain AI future is critical. This article will help you understand.',
           (SELECT article_type_id FROM article_types WHERE type = 'article'),
           (SELECT max(sort_order) FROM articles) + 1 
         );

COMMIT;
