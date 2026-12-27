-- products_origin_consistent keeps `barcode` for external foods. Relaxing it means
-- rebuilding the table, and dropping the old one would cascade into nutrients,
-- servings and categories, so custom foods get their own column.
ALTER TABLE products ADD COLUMN custom_barcode TEXT
    CONSTRAINT products_custom_barcode_owned
        CHECK (custom_barcode IS NULL OR source = 'USER');

CREATE INDEX products_custom_barcode_idx ON products (custom_barcode)
    WHERE custom_barcode IS NOT NULL;
