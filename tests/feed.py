from datetime import datetime
from pathlib import Path
import re
import unittest
import xml.etree.ElementTree as ET
from urllib.parse import urlsplit


ROOT = Path(__file__).resolve().parents[1]
ATOM = "{http://www.w3.org/2005/Atom}"
XML_LANG = "{http://www.w3.org/XML/1998/namespace}lang"
DATE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(Z|[+-]\d{2}:\d{2})$")


def child(element, name):
    return element.findall(ATOM + name)


def one(element, name):
    found = child(element, name)
    assert len(found) == 1, f"{element.tag} needs one {name}, found {len(found)}"
    return found[0]


class Atom(unittest.TestCase):
    def test_fixture_is_valid_atom_1_0(self):
        root = ET.fromstring((ROOT / "tests/fixtures/feed.atom").read_text(encoding="utf-8"))
        for element in root.iter():
            self.assertTrue(element.tag.startswith(ATOM), element.tag)
        self.assertEqual(root.tag, ATOM + "feed")
        self.assertEqual(root.get(XML_LANG), "fr")
        feed_names = {child.tag.removeprefix(ATOM) for child in root}
        self.assertLessEqual(feed_names, {"id", "title", "updated", "link", "author", "entry"})

        feed_id = one(root, "id").text
        self.assertTrue(urlsplit(feed_id).scheme and " " not in feed_id)
        self.assertTrue(one(root, "title").text)
        feed_updated = one(root, "updated").text
        self.assertRegex(feed_updated, DATE)
        datetime.fromisoformat(feed_updated.replace("Z", "+00:00"))
        links = {link.get("rel", "alternate") for link in child(root, "link")}
        self.assertLessEqual(links, {"alternate", "self"})
        self.assertIn("alternate", links)
        for link in child(root, "link"):
            self.assertTrue(urlsplit(link.get("href")).scheme)
        self.assertTrue(one(root.find(ATOM + "author"), "name").text)

        entries = child(root, "entry")
        self.assertTrue(entries)
        ids = set()
        newest = ""
        for entry in entries:
            names = {item.tag.removeprefix(ATOM) for item in entry}
            self.assertLessEqual(names, {"id", "title", "link", "published", "updated", "summary"})
            entry_id = one(entry, "id").text
            self.assertNotIn(entry_id, ids)
            ids.add(entry_id)
            self.assertTrue(one(entry, "title").text)
            for link in child(entry, "link"):
                self.assertEqual(link.get("rel"), "alternate")
                self.assertTrue(urlsplit(link.get("href")).scheme)
            for name in ("published", "updated"):
                for item in child(entry, name):
                    self.assertRegex(item.text, DATE)
                    datetime.fromisoformat(item.text.replace("Z", "+00:00"))
            updated = one(entry, "updated").text
            newest = max(newest, updated)
            for summary in child(entry, "summary"):
                self.assertEqual(summary.get("type"), "text")
        self.assertEqual(feed_updated, newest)

        self.assertEqual(one(root, "title").text, "Example & Co")
        self.assertEqual(one(entries[0], "title").text, 'Un <article> & "plus"')
        self.assertEqual(child(entries[0], "link")[0].get("href"), "https://example.org/articles/1?x=1&y=2")
        self.assertEqual(one(entries[0], "summary").text, "Résumé 'ok'")


if __name__ == "__main__":
    unittest.main()
