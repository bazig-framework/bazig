import { describe, expect, it } from "vitest";
import { createEditorExtensions, roundTripHtml } from "../extensions";
import { isSafeLinkUrl } from "../url";

describe("editor extensions", () => {
  it("registers the journal schema extensions", () => {
    const names = createEditorExtensions().map((extension) => extension.name);
    expect(names).toContain("figure");
    expect(names).toContain("figcaption");
    expect(names).toContain("image");
    expect(names).toContain("link");
  });

  it("round-trips figure, image attributes and titled links", () => {
    const html =
      '<figure><img src="/media/0123456789abcdef.png" alt="A &amp; B" title="Photo" width="640" height="480"><figcaption>Legende</figcaption></figure>' +
      '<p><a href="/articles/other" title="Lire">lien</a></p>';
    expect(roundTripHtml(html)).toBe(html);
  });

  it("round-trips a figure without a caption and keeps empty alt", () => {
    const html = '<figure><img src="/media/abc.png" alt=""></figure>';
    expect(roundTripHtml(html)).toBe(html);
  });

  it("clamps h1 away while preserving h2 through h4", () => {
    const html = "<h1>One</h1><h2>Two</h2><h3>Three</h3><h4>Four</h4>";
    expect(roundTripHtml(html)).toBe("<p>One</p><h2>Two</h2><h3>Three</h3><h4>Four</h4>");
  });

  it("drops unsafe link marks and never emits target or rel", () => {
    expect(roundTripHtml('<p><a href="javascript:alert(1)">bad</a></p>')).toBe("<p>bad</p>");
    expect(roundTripHtml('<p><a href="data:text/html,hi">bad</a></p>')).toBe("<p>bad</p>");
    expect(roundTripHtml('<p><a href="vbscript:msgbox(1)">bad</a></p>')).toBe("<p>bad</p>");
    expect(
      roundTripHtml('<p><a href="https://example.com" target="_blank" rel="noopener">good</a></p>'),
    ).toBe('<p><a href="https://example.com">good</a></p>');
  });

  it("validates link URLs the same way as the server", () => {
    for (const valid of [
      "/articles/other",
      "relative/path",
      "../up",
      "#section",
      "?q=1",
      "http://example.com/a?b=1",
      "https://example.com",
      "mailto:editor@example.com",
    ]) {
      expect(isSafeLinkUrl(valid), valid).toBe(true);
    }
    for (const invalid of [
      "",
      "   ",
      "javascript:alert(1)",
      "JaVaScRiPt:alert(1)",
      "data:text/html,<script>",
      "vbscript:msgbox(1)",
      "java\nscript:alert(1)",
      "java\tscript:alert(1)",
      "javascript:alert(1)\\",
      "/\\evil.example",
      "ftp://example.com",
      "http://",
    ]) {
      expect(isSafeLinkUrl(invalid), invalid).toBe(false);
    }
  });
});
