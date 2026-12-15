// Unit tests for build progress formatting and helpers.

fn test_format_elapsed() {
    assert(format_elapsed(0) == "0.0s");
    assert(format_elapsed(450000000) == "0.4s");
    assert(format_elapsed(1250000000) == "1.2s");
    assert(format_elapsed(12300000000) == "12.3s");
    assert(format_elapsed(59900000000) == "59.9s");
    assert(format_elapsed(60000000000) == "1m 00s");
    assert(format_elapsed(64000000000) == "1m 04s");
    assert(format_elapsed(125000000000) == "2m 05s");
}

fn test_format_bytes() {
    assert(format_bytes(0) == "0 B");
    assert(format_bytes(512) == "512 B");
    assert(format_bytes(2048) == "2 KB");
    assert(format_bytes(1024 * 1024) == "1.0 MB");
    assert(format_bytes(18 * 1024 * 1024 + 410 * 1024) == "18.4 MB");
}

fn test_strings_has_suffix() {
    assert(strings_has_suffix("main.sl", ".sl"));
    assert(!strings_has_suffix("main.go", ".sl"));
    assert(strings_has_suffix("app_test.sl", "_test.sl"));
    assert(!strings_has_suffix("sl", ".sl"));
}
