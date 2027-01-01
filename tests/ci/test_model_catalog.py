import unittest

from scripts.ci import model_catalog


class ModelCatalogTests(unittest.TestCase):
    def test_every_catalog_entry_is_read(self):
        for (path, repo), count in zip(model_catalog.CATALOGS, (7, 4)):
            source = (model_catalog.ROOT / path).read_text()
            _, entries = model_catalog.parse(source, repo)
            self.assertEqual(len(entries), count)

    def test_wrong_size_hash_and_missing_file_are_reported(self):
        tree = [{'path': 'a', 'size': 10, 'lfs': {'oid': 'aa'}}, {'path': 'b', 'size': 5}]
        self.assertEqual(model_catalog.mismatches([('a', 10, 'aa'), ('b', 5, 'bb')], tree), [])
        self.assertEqual(len(model_catalog.mismatches([('a', 11, 'ab'), ('c', 1, 'cc')], tree)), 3)


if __name__ == '__main__':
    unittest.main()
