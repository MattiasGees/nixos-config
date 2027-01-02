"""Tests for subtitle-repair.py: python3 modules/media/test_subtitle_repair.py"""

import contextlib
import importlib.util
import io
import os
import stat
import tempfile
import unittest

spec = importlib.util.spec_from_file_location(
    "subtitle_repair", os.path.join(os.path.dirname(os.path.abspath(__file__)), "subtitle-repair.py"))
repair = importlib.util.module_from_spec(spec)
spec.loader.exec_module(repair)


class RepairTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = tmp.name

    def write(self, name, content):
        path = os.path.join(self.root, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as f:
            f.write(content if isinstance(content, bytes) else content.encode())
        return path

    def read(self, path):
        with open(path, "rb") as f:
            return f.read().decode()

    def run_repair(self, *roots):
        """Returns (exit status, output)."""
        output = io.StringIO()
        with contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
            status = repair.main(roots or [self.root])
        return status, output.getvalue()

    def test_repairs_the_known_symbols(self):
        path = self.write("Show/ep.en.srt", "â™ª I will follow you â™ª\nFIANCÃ©, fiancÃƒÂ©, aÃ\u00ad\n")
        status, output = self.run_repair()
        self.assertEqual(self.read(path), "♪ I will follow you ♪\nFIANCé, fiancé, aí\n")
        self.assertEqual(status, 0)
        self.assertIn("ep.en.srt': 5", output)

    def test_leaves_correct_text_alone(self):
        text = "É… AMANHÃ… ♪ Olá, você ♪ NÃO Ã™ â€”\n"
        path = self.write("ep.pt-BR.srt", text)
        before = os.stat(path)
        self.assertEqual(self.run_repair(), (0, ""))
        self.assertEqual(self.read(path), text)
        self.assertEqual(os.stat(path).st_ino, before.st_ino)
        self.assertEqual(os.stat(path).st_mtime_ns, before.st_mtime_ns)

    def translation(self, *lines):
        cues = ["# Subtitles translated with gemma4-12b # ", *lines]
        return "\n\n".join(f"{i}\n00:00:0{i},000 --> 00:00:0{i},900\n{cue}" for i, cue in enumerate(cues, start=1)) + "\n"

    def test_repairs_line_breaks_and_italics_in_translations(self):
        # left: what the model wrote (all seen on 2027-01-01)
        for broken, fixed in [
            ("Ik wou dat ik hem\\op een loopband kon krijgen.", "Ik wou dat ik hem\nop een loopband kon krijgen."),
            ("Nu moet ik alleen nog\\>je controleren", "Nu moet ik alleen nog\nje controleren"),
            ("ELA ESTAVA VAGANDO\\ Pelos corredores.", "ELA ESTAVA VAGANDO\nPelos corredores."),
            ("NÃO EXISTE\\COISA QUE SEJA\\SUFICIENTE.", "NÃO EXISTE\nCOISA QUE SEJA\nSUFICIENTE."),
            ("<i>De Heer roept u.\\i0}</i>", "<i>De Heer roept u.</i>"),
            ("<i>Ja.\\i0</i>", "<i>Ja.</i>"),
            ('<i>"Federico\'s vriend."\\</i>', '<i>"Federico\'s vriend."</i>'),
            ("<i>Kumbaya.\nEen bonus?\\i\\i}</i>", "<i>Kumbaya.\nEen bonus?</i>"),
            ("Dat was het.\\", "Dat was het."),
        ]:
            with self.subTest(broken):
                path = self.write("ep.nl.srt", self.translation(broken, "Hallo."))
                status, output = self.run_repair()
                self.assertEqual(self.read(path), self.translation(fixed, "Hallo."))
                self.assertEqual(status, 0)
                self.assertIn("ep.nl.srt", output)

    def test_gives_words_in_translations_their_n_back(self):
        # left: what the model wrote (seen on 2027-01-01 and 2027-01-02)
        for broken, fixed in [
            ("Você pode assinar os papéis ou\não pode.", "Você pode assinar os papéis ou\nnão pode."),
            ("A MAMÃE DELA\nÃO FOI CHAMADA?", "A MAMÃE DELA\nNÃO FOI CHAMADA?"),
            ("E\nENHUMA MARATONA EM BREVE--", "E\nNENHUMA MARATONA EM BREVE--"),
        ]:
            with self.subTest(broken):
                path = self.write("ep.pt-BR.srt", self.translation(broken))
                status, output = self.run_repair()
                self.assertEqual(self.read(path), self.translation(fixed))
                self.assertEqual(status, 0)
                self.assertIn("ep.pt-BR.srt': 1", output)

    def test_adds_no_n_anywhere_else(self):
        text = self.translation("Não, nenhuma.\nNÃO ESTÃO.\nE o pão?", "<i>então\nnão</i>")
        path = self.write("ep.pt-BR.srt", text)
        other = self.write("ep.pt.srt", "1\n00:00:01,000 --> 00:00:02,000\nou\não pode\n")
        self.assertEqual(self.run_repair(), (0, ""))
        self.assertEqual(self.read(path), text)
        self.assertIn("\não pode", self.read(other))

    def test_keeps_positions_in_translations(self):
        path = self.write("ep.nl.srt", self.translation("{\\an8}Boven", "{\\an8\\i1}Ook"))
        self.assertEqual(self.run_repair(), (0, ""))
        self.assertEqual(self.read(path), self.translation("{\\an8}Boven", "{\\an8\\i1}Ook"))

    def test_leaves_backslashes_in_other_subtitles(self):
        text = "1\n00:00:01,000 --> 00:00:02,000\nC:\\Users, AC\\DC\n"
        path = self.write("ep.en.srt", text)
        self.assertEqual(self.run_repair(), (0, ""))
        self.assertEqual(self.read(path), text)

    def test_soft_hyphen_after_a_capital_is_not_an_accent(self):
        path = self.write("ep.pt-BR.srt", "AMANHÃ\u00ad\n")
        self.assertEqual(self.run_repair(), (0, ""))
        self.assertEqual(self.read(path), "AMANHÃ\u00ad\n")

    def test_logs_file_names_that_cannot_be_printed(self):
        self.addCleanup(setattr, repair, "repair", repair.repair)
        self.addCleanup(setattr, repair.os, "walk", os.walk)
        # macOS doesn't allow such names on disk
        repair.os.walk = lambda root, onerror: [(root, [], ["caf\udce9.srt", "x.srt"])]
        repair.repair = lambda path: 1
        output = io.TextIOWrapper(io.BytesIO(), encoding="utf-8")
        with contextlib.redirect_stdout(output):
            self.assertEqual(repair.main(["/library"]), 0)
            output.flush()
        self.assertEqual(output.buffer.getvalue().decode().count("repaired"), 2)

    def test_keeps_line_endings_byte_order_mark_and_mode(self):
        path = self.write("ep.en.srt", "\ufeff1\r\nâ™ª\r\n\n")
        os.chmod(path, 0o664)
        self.run_repair()
        self.assertEqual(self.read(path), "\ufeff1\r\n♪\r\n\n")
        self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o664)

    def test_a_hard_linked_download_is_not_changed(self):
        original = self.write("Downloads/ep.srt", "â™ª")
        os.makedirs(os.path.join(self.root, "Series"))
        linked = os.path.join(self.root, "Series/ep.srt")
        os.link(original, linked)
        self.run_repair(os.path.join(self.root, "Series"))
        self.assertEqual(self.read(linked), "♪")
        self.assertEqual(self.read(original), "â™ª")

    def test_only_srt_files_outside_subs_folders(self):
        paths = [self.write(name, "â™ª") for name in ("Subs/2_English.srt", "subs/ep/en.srt", "ep.nfo", "ep.srt.tmp")]
        self.assertEqual(self.run_repair(), (0, ""))
        for path in paths:
            self.assertEqual(self.read(path), "â™ª")

    def test_skips_other_encodings_and_links(self):
        latin = self.write("ep.nl.srt", "één â".encode("latin-1"))
        os.symlink(os.path.join(self.root, "gone"), os.path.join(self.root, "broken.srt"))
        os.symlink(self.write("target.txt", "â™ª"), os.path.join(self.root, "link.srt"))
        self.assertEqual(self.run_repair(), (0, ""))
        with open(latin, "rb") as f:
            self.assertEqual(f.read(), "één â".encode("latin-1"))
        self.assertTrue(os.path.islink(os.path.join(self.root, "link.srt")))

    def test_second_run_changes_nothing(self):
        self.write("ep.en.srt", "â™ª")
        self.run_repair()
        self.assertEqual(self.run_repair(), (0, ""))

    @unittest.skipIf(os.geteuid() == 0, "root can write everywhere")
    def test_a_folder_it_cannot_write_to_does_not_stop_the_rest(self):
        locked = self.write("a/ep.en.srt", "â™ª")
        fine = self.write("b/ep.en.srt", "â™ª")
        os.chmod(os.path.dirname(locked), 0o555)
        self.addCleanup(os.chmod, os.path.dirname(locked), 0o755)
        status, output = self.run_repair()
        self.assertEqual(status, 1)
        self.assertIn("a/ep.en.srt", output)
        self.assertEqual(self.read(locked), "â™ª")
        self.assertEqual(self.read(fine), "♪")

    def test_missing_library_fails(self):
        status, output = self.run_repair(os.path.join(self.root, "gone"))
        self.assertEqual(status, 1)
        self.assertIn("gone", output)

    def test_leaves_no_temporary_files(self):
        self.write("ep.en.srt", "â™ª")
        self.run_repair()
        self.assertEqual(os.listdir(self.root), ["ep.en.srt"])


if __name__ == "__main__":
    unittest.main()
