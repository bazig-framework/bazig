-- Without `id DESC` this index cannot serve the order of a category page.
DROP INDEX articles_by_category;
CREATE INDEX articles_by_category ON articles(category_id, status, published_at DESC, id DESC);
