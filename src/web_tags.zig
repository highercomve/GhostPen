//! Reading HTML tags, and telling a page's own text from the chrome around
//! it: menus, hidden parts, edit links, the regions outside its main content.
const std = @import("std");

pub fn inList(comptime list: []const []const u8, name: []const u8) bool {
    inline for (list) |t| {
        if (std.ascii.eqlIgnoreCase(t, name)) return true;
    }
    return false;
}

pub fn tagNameEnd(html: []const u8, start: usize) usize {
    var j = start;
    while (j < html.len and (std.ascii.isAlphanumeric(html[j]) or html[j] == '-' or html[j] == ':')) : (j += 1) {}
    return j;
}

pub fn tagEnd(html: []const u8, start: usize) ?usize {
    var quote: ?u8 = null;
    for (html[start..], start..) |c, i| {
        if (quote) |q| {
            if (c == q) quote = null;
        } else switch (c) {
            '\'', '"' => quote = c,
            '>' => return i,
            else => {},
        }
    }
    return null;
}

pub fn attribute(attrs: []const u8, key: []const u8) ?[]const u8 {
    var rest = attrs;
    const ws = " \t\r\n";
    while (rest.len > 0) {
        rest = std.mem.trimStart(u8, rest, ws ++ "/");
        if (rest.len == 0) break;
        const end = std.mem.indexOfAny(u8, rest, ws ++ "=") orelse rest.len;
        const name = rest[0..end];
        rest = std.mem.trimStart(u8, rest[end..], ws);
        var value: []const u8 = "";
        if (rest.len > 0 and rest[0] == '=') {
            rest = std.mem.trimStart(u8, rest[1..], ws);
            if (rest.len == 0) return null;
            if (rest[0] == '"' or rest[0] == '\'') {
                const stop = std.mem.indexOfScalarPos(u8, rest, 1, rest[0]) orelse return null;
                value = rest[1..stop];
                rest = rest[stop + 1 ..];
            } else {
                const stop = std.mem.indexOfAny(u8, rest, ws) orelse rest.len;
                value = rest[0..stop];
                rest = rest[stop..];
            }
        }
        if (std.ascii.eqlIgnoreCase(name, key)) return value;
    }
    return null;
}

/// Case-insensitive search for a `</script`-style close, from `from`.
pub fn findClose(html: []const u8, from: usize, close: []const u8) ?usize {
    var i = from;
    while (i + close.len <= html.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(html[i .. i + close.len], close)) return i;
    }
    return null;
}

/// ARIA roles of parts that lead around a site instead of saying something.
const chrome_roles = [_][]const u8{ "navigation", "search", "menu", "menubar", "toolbar", "banner", "contentinfo", "dialog", "alertdialog" };
/// Class names that mean the same on many sites: text for screen readers
/// only, skip links, and the parts wikis and doc generators add to an article.
const chrome_classes = [_][]const u8{
    "sr-only",         "visually-hidden", "screen-reader-text", "skip-link",    "skiplink",
    "breadcrumb",      "breadcrumbs",     "headerlink",         "mw-jump-link", "mw-editsection",
    "mw-portlet-lang", "mw-indicators",   "catlinks",           "printfooter",  "navbox",
    "noprint",
};
/// Elements that can hold a region; the others are read whatever they say.
const containers = [_][]const u8{ "div", "section", "header", "span", "ul", "ol", "a", "table", "details", "p", "dialog" };

/// Whether the element `<name attrs>` is chrome: hidden, or marked as
/// navigation by its role or class.
pub fn isChrome(name: []const u8, attrs: []const u8) bool {
    if (!inList(&containers, name)) return false;
    if (std.ascii.eqlIgnoreCase(name, "dialog")) return true;
    if (attribute(attrs, "hidden")) |value| if (!std.ascii.eqlIgnoreCase(value, "until-found")) return true;
    if (attribute(attrs, "aria-hidden")) |value| if (std.ascii.eqlIgnoreCase(value, "true")) return true;
    if (attribute(attrs, "role")) |role| if (inList(&chrome_roles, role)) return true;
    var classes = std.mem.tokenizeAny(u8, attribute(attrs, "class") orelse "", " \t\r\n");
    while (classes.next()) |class| if (inList(&chrome_classes, class)) return true;
    return false;
}

/// Where the element `name` whose open tag ended before `from` closes: past
/// its own `</name>`, elements of the same name inside it counted. Null when
/// it never closes.
pub fn elementEnd(html: []const u8, name: []const u8, from: usize) ?usize {
    var depth: usize = 1;
    var i = from;
    while (std.mem.indexOfScalarPos(u8, html, i, '<')) |open| {
        if (std.mem.startsWith(u8, html[open..], "<!--")) {
            i = (std.mem.indexOfPos(u8, html, open + 4, "-->") orelse return null) + 3;
            continue;
        }
        const closing = open + 1 < html.len and html[open + 1] == '/';
        const start = open + 1 + @as(usize, @intFromBool(closing));
        const stop = tagNameEnd(html, start);
        const found = html[start..stop];
        i = @max(stop, open + 1);
        if (!closing and (std.ascii.eqlIgnoreCase(found, "script") or std.ascii.eqlIgnoreCase(found, "style"))) {
            // Their text can hold anything that looks like a tag.
            i = findClose(html, stop, if (found.len == 5) "</style" else "</script") orelse return null;
            continue;
        }
        if (!std.ascii.eqlIgnoreCase(found, name)) continue;
        const end = (tagEnd(html, stop) orelse return null) + 1;
        i = end;
        if (!closing) {
            depth += 1;
        } else {
            depth -= 1;
            if (depth == 0) return end;
        }
    }
    return null;
}

/// The inside of the page's main content, when it says which part that is:
/// its `<main>` (or `role="main"`), else its only `<article>`.
pub fn mainRegion(html: []const u8) ?[]const u8 {
    var article: ?[]const u8 = null;
    var articles: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, html, i, '<')) |open| {
        const stop = tagNameEnd(html, open + 1);
        i = @max(stop, open + 1);
        const name = html[open + 1 .. stop];
        if (std.mem.startsWith(u8, html[open..], "<!--")) {
            i = (std.mem.indexOfPos(u8, html, open + 4, "-->") orelse break) + 3;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(name, "script") or std.ascii.eqlIgnoreCase(name, "style")) {
            i = findClose(html, stop, if (name.len == 5) "</style" else "</script") orelse break;
            continue;
        }
        if (name.len == 0) continue;
        const end = tagEnd(html, stop) orelse break;
        const attrs = html[stop..end];
        const is_main = std.ascii.eqlIgnoreCase(name, "main") or
            (inList(&containers, name) and std.ascii.eqlIgnoreCase(attribute(attrs, "role") orelse "", "main"));
        if (is_main) return inside(html, name, end + 1);
        if (std.ascii.eqlIgnoreCase(name, "article")) {
            articles += 1;
            article = inside(html, name, end + 1);
        }
        i = end + 1;
    }
    return if (articles == 1) article else null;
}

fn inside(html: []const u8, name: []const u8, from: usize) ?[]const u8 {
    const end = elementEnd(html, name, from) orelse return null;
    return html[from..std.mem.lastIndexOfScalar(u8, html[0..end], '<').?];
}

test "an element ends at its own close tag, not at a nested one or one in a script" {
    const html = "<div>a<div>b</div><script>'</div>'</script><!-- </div> -->c</div>d";
    try std.testing.expectEqualStrings("d", html[elementEnd(html, "div", 5).?..]);
    try std.testing.expectEqual(null, elementEnd("<div>never closed", "div", 5));
}

test "chrome is told by role, class and hidden attributes" {
    try std.testing.expect(isChrome("div", " role=\"navigation\""));
    try std.testing.expect(isChrome("span", " class='x mw-editsection'"));
    try std.testing.expect(isChrome("ul", " hidden"));
    try std.testing.expect(!isChrome("div", " hidden=\"until-found\""));
    try std.testing.expect(!isChrome("div", " class=\"navbox-like\""));
    try std.testing.expect(!isChrome("body", " class=\"noprint\""));
}

test "the main region: main, a role, or a page's only article" {
    try std.testing.expectEqualStrings("x", mainRegion("<nav>n</nav><main id=m>x</main>").?);
    try std.testing.expectEqualStrings("y", mainRegion("<div class=a role=main>y</div>").?);
    try std.testing.expectEqualStrings("z", mainRegion("<article>z</article>").?);
    try std.testing.expectEqual(null, mainRegion("<article>1</article><article>2</article>"));
}
