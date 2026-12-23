//! One app for each mistake in a route tree. `zig build route_errors` compiles one case at a time
//! and compares the compile error with `wrong_pages.zon`: the message is what a page author reads.
//! A new rule in `check.zig` gets a case here and a row there.
const std = @import("std");
const route = @import("route.zig");

const case = @field(@This(), @import("case").name);

const Services = struct {
    pub fn cancel(_: *Services, _: route.Ticket) void {}
};

const Ui = struct {
    const Mark = enum(u32) { _ };
    pub fn open_scope(_: *Ui, _: u16, _: u16, _: u32) error{TooDeep}!Mark {
        return @fromBackingInt(0);
    }
    pub fn close_scope(_: *Ui, _: Mark) void {}
};

/// A correct app around the page of a case.
fn With(comptime Note: type, comptime options: route.Options) type {
    return struct {
        const app = route.App(Services, Ui, .layout(.window, Window, .{}, &.{
            .page(.other, Other, .{}),
            .page(.note, Note, options),
        }));
        const Window = Frame(@This());
        const Other = Blank(@This());
    };
}

fn Frame(comptime Tree: type) type {
    return struct {
        const Cx = Tree.app.Cx(@This());
        pub fn draw(_: *@This(), cx: *Cx) Cx.Error!void {
            try cx.outlet();
        }
        pub fn loading(_: *@This(), _: *Cx.Early) Cx.Error!void {}
        pub fn failed(_: *@This(), _: *Cx.Early, _: Tree.app.Failure) Cx.Error!void {}
    };
}

fn Blank(comptime Tree: type) type {
    return struct {
        const Cx = Tree.app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
}

test "compile" {
    const app = case.app;
    var services: app.Services = .{};
    var router: app.Router = try .init(std.testing.allocator, &services, .other);
    defer router.deinit();
    router.step();
    var ui: app.Ui = .{};
    try router.draw(&ui);
}

// ---- The tree ----

const root_is_page = struct {
    const app = route.App(Services, Ui, .page(.other, Other, .{}));
    const Other = Blank(@This());
};

const root_params = struct {
    const app = route.App(Services, Ui, .layout(.window, Window, .{}, &.{
        .page(.other, Other, .{}),
    }));
    const Window = struct {
        pub const Params = struct { id: u32 };
    };
    const Other = Blank(@This());
};

const no_page = struct {
    const app = route.App(Services, Ui, .layout(.window, Window, .{}, &.{
        .panel(.other, Other, .{}),
    }));
    const Window = Frame(@This());
    const Other = Blank(@This());
};

const deep_overlay = struct {
    const app = route.App(Services, Ui, .layout(.window, Window, .{}, &.{
        .page(.other, Other, .{}),
        .layout(.list, List, .{}, &.{.overlay(.note, Note, .{})}),
    }));
    const Window = Frame(@This());
    const Other = Blank(@This());
    const List = struct {};
    const Note = struct {};
};

const same_name = struct {
    const app = route.App(Services, Ui, .layout(.window, Window, .{}, &.{
        .page(.other, Other, .{}),
        .page(.other, Note, .{}),
    }));
    const Window = Frame(@This());
    const Other = struct {};
    const Note = struct {};
};

const same_file = struct {
    const app = route.App(Services, Ui, .layout(.window, Window, .{}, &.{
        .page(.other, Other, .{}),
        .page(.note, Other, .{}),
    }));
    const Window = Frame(@This());
    const Other = struct {};
};

const same_param = struct {
    const app = route.App(Services, Ui, .layout(.window, Window, .{}, &.{
        .page(.other, Other, .{}),
        .layout(.list, List, .{}, &.{.page(.note, Note, .{})}),
    }));
    const Window = Frame(@This());
    const Other = Blank(@This());
    const List = struct {
        pub const Params = struct { id: u32 };
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
    const Note = struct {
        pub const Params = struct { id: u32 };
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const not_in_tree = struct {
    const app = route.App(Services, Ui, .layout(.window, Window, .{}, &.{
        .page(.other, Other, .{}),
    }));
    const Window = Frame(@This());
    const Other = struct {
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {
            _ = @sizeOf(Note.Cx);
        }
    };
    const Note = struct {
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

// ---- The app around the pages ----

const no_failed = struct {
    const app = route.App(Services, Ui, .layout(.window, Window, .{}, &.{
        .page(.other, Other, .{}),
    }));
    const Window = struct {
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
        pub fn loading(_: *@This(), _: *Cx.Early) Cx.Error!void {}
    };
    const Other = Blank(@This());
};

const no_loading = struct {
    const app = route.App(Services, Ui, .layout(.window, Window, .{}, &.{
        .page(.other, Other, .{}),
    }));
    const Window = struct {
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
        pub fn failed(_: *@This(), _: *Cx.Early, _: app.Failure) Cx.Error!void {}
    };
    const Other = Blank(@This());
};

const no_cancel = struct {
    const app = route.App(struct {}, Ui, .layout(.window, Window, .{}, &.{
        .page(.other, Other, .{}),
    }));
    const Window = Frame(@This());
    const Other = Blank(@This());
};

const no_scope = struct {
    const Plain = struct {};
    const app = route.App(Services, Plain, .layout(.window, Window, .{}, &.{
        .page(.other, Other, .{}),
    }));
    const Window = Frame(@This());
    const Other = Blank(@This());
};

const service_page = struct {
    const Holder = struct {
        note: ?*Note = null,
        pub fn cancel(_: *Holder, _: route.Ticket) void {}
    };
    const app = route.App(Holder, Ui, .layout(.window, Window, .{}, &.{
        .page(.other, Other, .{}),
        .page(.note, Note, .{}),
    }));
    const Window = Frame(@This());
    const Other = Blank(@This());
    const Note = struct {
        pub const saved = .{};
        top: u32 = 0,
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

// ---- The limits of a node ----

const few_contexts = struct {
    const app = With(Note, .{ .contexts = 1 }).app;
    const Note = struct {
        pub const Params = struct { id: u32 };
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const no_contexts = struct {
    const app = With(Note, .{ .contexts = 0 }).app;
    const Note = struct {
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const few_saved = struct {
    const app = With(Note, .{ .contexts = 8, .saved = 4 }).app;
    const Note = struct {
        pub const saved = .{.top};
        top: u32 = 0,
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

// ---- The declarations of a page ----

const missing_draw = struct {
    const app = With(Note, .{}).app;
    const Note = struct {};
};

const wrong_draw = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        const Cx = app.Cx(@This());
        pub fn draw(_: *Cx) Cx.Error!void {}
    };
};

const misspelled = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
        pub fn laoding(_: *@This(), _: *Cx.Early) Cx.Error!void {}
    };
};

const slice_params = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const Params = struct { name: []const u8 };
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const float_params = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const Params = struct { zoom: f32 };
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const data_no_load = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const Data = struct { text: []const u8 };
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const event_no_receive = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const Event = union(enum) { renamed };
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const depends_no_function = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const Depends = struct { revision: u32 };
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const slice_depends = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const Depends = struct { filter: []const u8 };
        const Cx = app.Cx(@This());
        pub fn depends(_: *const @This(), _: Cx.Inputs) Depends {
            return .{ .filter = "" };
        }
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

// ---- The state of a page ----

const no_saved = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        top: u32 = 0,
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const saved_list = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const saved = .{.rows};
        rows: std.ArrayList(u8) = .empty,
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
        pub fn deinit(note: *@This(), d: Cx.Deinit) void {
            note.rows.deinit(d.gpa);
        }
    };
};

const no_default = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const saved = .{};
        top: u32,
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const pointer_state = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const saved = .{};
        title: []const u8 = "",
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const no_deinit = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const saved = .{};
        rows: std.ArrayList(u8) = .empty,
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

// ---- The exact form of each declaration ----

const load_no_error = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const Data = struct { n: u32 };
        pub fn load(_: Cx.Load) ?Data {
            return .{ .n = 1 };
        }
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const load_arguments = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const Data = struct { n: u32 };
        pub fn load(_: Cx.Load, _: u32) route.LoadError!?Data {
            return .{ .n = 1 };
        }
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const wrong_depends = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const Depends = struct { n: u32 };
        pub fn depends(_: Cx.Inputs) Depends {
            return .{ .n = 1 };
        }
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const wrong_receive = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const Event = union(enum) { renamed };
        pub fn receive(_: *@This(), _: Event) void {}
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const slice_event = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const Event = union(enum) { renamed: []const u8 };
        pub fn receive(_: *@This(), _: Cx.Receive) route.LoadError!void {}
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const wrong_loading = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub fn loading(_: *@This(), _: *Cx) Cx.Error!void {}
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const wrong_failed = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub fn failed(_: *@This(), _: *Cx.Early) Cx.Error!void {}
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const wrong_pinned = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub fn pinned(_: *const @This()) u32 {
            return 1;
        }
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const wrong_deinit = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub fn deinit(_: *@This(), _: std.mem.Allocator) void {}
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const wrong_save = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const Saved = struct { n: u32 };
        pub fn save(_: *const @This()) u32 {
            return 1;
        }
        pub fn restore(_: *@This(), _: Saved) void {}
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const wrong_restore = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const Saved = struct { n: u32 };
        pub fn save(_: *const @This()) Saved {
            return .{ .n = 1 };
        }
        pub fn restore(_: *@This(), _: u32) void {}
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const save_no_restore = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const Saved = struct { n: u32 };
        pub fn save(_: *const @This()) Saved {
            return .{ .n = 1 };
        }
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const params_enum = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const Params = enum { one, two };
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const title_function = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub fn title(_: *const @This()) []const u8 {
            return "note";
        }
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const needs_other_page = struct {
    const app = route.App(Services, Ui, .layout(.window, Window, .{}, &.{
        .page(.other, Other, .{}),
        .page(.note, Note, .{}),
    }));
    const Window = Frame(@This());
    const Other = Blank(@This());
    const Note = struct {
        pub const needs = .{Other};
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const needs_no_list = struct {
    const app = route.App(Services, Ui, .layout(.window, Window, .{}, &.{
        .page(.other, Other, .{}),
        .page(.note, Note, .{}),
    }));
    const Window = Frame(@This());
    const Other = Blank(@This());
    const Note = struct {
        pub const needs = Other;
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const saved_wrong_name = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const saved = .{.dratf};
        draft: u32 = 0,
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const saved_no_list = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const saved = .top;
        top: u32 = 0,
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const hidden_slice = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const saved = .{};
        head: struct { title: []const u8 = "" } = .{},
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const hidden_pointer = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const saved = .{};
        head: ?struct { next: *u32 } = null,
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

const optional_list = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const saved = .{};
        rows: ?std.ArrayList(u8) = null,
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
};

// ---- What a page does in `draw` ----

const undeclared_need = struct {
    const app = route.App(Services, Ui, .layout(.window, Window, .{}, &.{
        .page(.other, Other, .{}),
        .page(.note, Note, .{}),
    }));
    const Window = struct {
        pub const Data = struct { rows: u32 };
        const Cx = app.Cx(@This());
        pub fn load(_: Cx.Load) route.LoadError!?Data {
            return .{ .rows = 1 };
        }
        pub fn draw(_: *@This(), cx: *Cx) Cx.Error!void {
            try cx.outlet();
        }
        pub fn loading(_: *@This(), _: *Cx.Early) Cx.Error!void {}
        pub fn failed(_: *@This(), _: *Cx.Early, _: app.Failure) Cx.Error!void {}
    };
    const Other = Blank(@This());
    const Note = struct {
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), cx: *Cx) Cx.Error!void {
            _ = cx.layout(Window).rows;
        }
    };
};

const no_layout_data = struct {
    const app = route.App(Services, Ui, .layout(.window, Window, .{}, &.{
        .page(.other, Other, .{}),
        .layout(.list, List, .{}, &.{.page(.note, Note, .{})}),
    }));
    const Window = Frame(@This());
    const Other = Blank(@This());
    const List = struct {
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), cx: *Cx) Cx.Error!void {
            try cx.outlet();
        }
    };
    const Note = struct {
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), cx: *Cx) Cx.Error!void {
            _ = cx.layout(List);
        }
    };
};

const other_page = struct {
    const app = route.App(Services, Ui, .layout(.window, Window, .{}, &.{
        .page(.other, Other, .{}),
        .page(.note, Note, .{}),
    }));
    const Window = Frame(@This());
    const Other = struct {
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), _: *Cx) Cx.Error!void {}
    };
    const Note = struct {
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), cx: *Cx) Cx.Error!void {
            _ = cx.layout(Other);
        }
    };
};

const page_outlet = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), cx: *Cx) Cx.Error!void {
            try cx.outlet();
        }
    };
};

const missing_param = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const Params = struct { id: u32 };
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), cx: *Cx) Cx.Error!void {
            cx.nav.go(.{ .note = .{} });
        }
    };
};

const wrong_param = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        pub const Params = struct { id: u32 };
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), cx: *Cx) Cx.Error!void {
            cx.nav.go(.{ .note = .{ .idd = 1 } });
        }
    };
};

const wrong_route = struct {
    const app = With(Note, .{}).app;
    const Note = struct {
        const Cx = app.Cx(@This());
        pub fn draw(_: *@This(), cx: *Cx) Cx.Error!void {
            cx.nav.go(.{ .nota = {} });
        }
    };
};
