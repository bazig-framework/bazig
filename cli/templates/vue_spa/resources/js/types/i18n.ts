export type Direction = "ltr" | "rtl";

export type PluralEntry = {
  other: string;
  [form: string]: string;
};

export type CatalogEntry = string | PluralEntry;
export type RawCatalog = Record<string, CatalogEntry>;
export type CatalogModule = { default: RawCatalog };
export type CatalogLoader = () => Promise<CatalogModule | RawCatalog>;
