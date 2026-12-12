from __future__ import annotations

import unittest

from helpers import workspace

from buildsys import expat

PRODUCER = {"XML_ExpatVersionInfo", "XML_ParserCreate", "XML_Parse", "_RNvCs1_10expat_capi16XML_ParserCreate"}


class OwnedExpatTests(unittest.TestCase):
    def test_each_tool_must_link_the_producer_and_no_c_expat(self) -> None:
        expat.check_symbols(dict.fromkeys(expat.TOOLS, PRODUCER))
        expat.check_symbols({**dict.fromkeys(expat.TOOLS, PRODUCER), "cmake": {"XML_ExpatVersionInfo"}})
        cases = (
            ({**dict.fromkeys(expat.TOOLS, PRODUCER), "cpack": PRODUCER | {"XmlInitEncoding", "XmlPrologStateInit"}},
             "cpack contains C Expat symbols: XmlInitEncoding, XmlPrologStateInit"),
            ({**dict.fromkeys(expat.TOOLS, PRODUCER), "ctest": {"XML_ExpatVersionInfo", "XML_ParserCreate"}},
             "ctest defines XML_ParserCreate without expat-parity symbols"),
            ({**dict.fromkeys(expat.TOOLS, PRODUCER), "cpack": PRODUCER - {"XML_ParserCreate"}},
             "cpack does not link an Expat parser"),
            ({**dict.fromkeys(expat.TOOLS, PRODUCER), "cmake": PRODUCER - {"XML_ExpatVersionInfo"}},
             "cmake does not link an Expat library"),
        )
        for images, message in cases:
            with self.subTest(message=message), self.assertRaises(expat.ExpatError) as caught:
                expat.check_symbols(images)
            self.assertEqual(str(caught.exception), message)

    def test_link_maps_must_extract_the_producer_and_not_the_bundled_library(self) -> None:
        with workspace() as build_tree:
            producer = "/rust/prefix/lib/libexpat.a(expat_capi.o)\n"
            for name in expat.TOOLS:
                (build_tree / f"{name}.map").write_text(producer)
            expat.check_link_maps(build_tree)
            (build_tree / "ctest.map").write_text(producer + "Utilities/cmexpat/libcmexpat.a(xmlparse.c.o)\n")
            with self.assertRaises(expat.ExpatError) as bundled:
                expat.check_link_maps(build_tree)
            self.assertEqual(str(bundled.exception), "ctest link map contains CMake's bundled expat")
            (build_tree / "ctest.map").write_text("Source/libCMakeLib.a(cmXMLParser.cxx.o)\n")
            with self.assertRaises(expat.ExpatError) as missing:
                expat.check_link_maps(build_tree)
            self.assertEqual(str(missing.exception), "ctest link map lacks expat-parity archive members")

    def test_producer_must_share_the_rustls_rust_runtime(self) -> None:
        runtime = {"std-941601ef.std.5a98-cgu.03.rcgu.o", "core-82.core.76-cgu.00.rcgu.o"}
        producer = {"expat-9d63.expat.85ea-cgu.00.rcgu.o", "expat_capi.0cdd.rcgu.o",
                    "expat_capi.expat_capi.28c2-cgu.00.rcgu.o"}
        expat.check_shared_runtime(producer | runtime, runtime | {"rustls_ffi-17.rustls_ffi.9-cgu.0.rcgu.o"})
        with self.assertRaises(expat.ExpatError) as caught:
            expat.check_shared_runtime(producer | {"std-73f45a70.std.1b70-cgu.0.rcgu.o"}, runtime)
        self.assertEqual(str(caught.exception),
                         "expat-parity and Rustls archives carry different Rust runtimes: std-73f45a70.std.1b70-cgu.0.rcgu.o")

    def test_bundled_source_is_removed_and_must_exist(self) -> None:
        with workspace() as source:
            with self.assertRaises(expat.ExpatError):
                expat.remove_bundled(source)
            (source / "Utilities/cmexpat/lib").mkdir(parents=True)
            (source / "Utilities/cmexpat/lib/xmlparse.c").write_text("C expat")
            expat.remove_bundled(source)
            self.assertFalse((source / "Utilities/cmexpat").exists())
            self.assertTrue((source / "Utilities").is_dir())


if __name__ == "__main__":
    unittest.main()
