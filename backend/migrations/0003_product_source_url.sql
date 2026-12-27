-- The page a custom food's numbers were copied from.
ALTER TABLE products ADD COLUMN source_url TEXT
    CONSTRAINT products_source_url_http
        CHECK (
            source_url IS NULL
            OR source_url LIKE 'https://%'
            OR source_url LIKE 'http://%'
        );
