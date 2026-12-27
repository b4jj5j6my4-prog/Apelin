#!/usr/bin/env python3
"""Tests for public CI failure diagnostics; does not execute a build."""
import pathlib
import runpy
import unittest

MODULE = runpy.run_path(str(pathlib.Path(__file__).resolve().parents[2] / 'Scripts/annotate-build-failure.py'))


class BuildFailureAnnotations(unittest.TestCase):
    def test_error_keeps_following_detail(self):
        result = MODULE['contexts'](['prepare\n', 'error: missing catalog entries\n', '  first key\n', '  second key\n', 'done\n'])
        self.assertIn('error: missing catalog entries', result)
        self.assertIn('  first key', result)
        self.assertIn('  second key', result)

    def test_escapes_actions_data(self):
        self.assertEqual(MODULE['annotation'](['100%\r', 'next']), '::error title=Package build failure::100%25%0D%0Anext')

    def test_ansi_and_large_output_are_bounded(self):
        result = MODULE['contexts'](['\x1b[31merror: bad\x1b[0m\n'] + ['x' * 5000 + '\n'] * 1000)
        self.assertEqual(result[0], 'error: bad')
        self.assertLessEqual(len(result), 100)
        self.assertTrue(all(len(line) <= 2000 for line in result))


if __name__ == '__main__':
    unittest.main()
