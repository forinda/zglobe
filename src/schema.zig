//! Schemas are plain structs. Fields typed with rules (`String`, `Int`,
//! `Float`, `Email`, `Url`, `Uuid`, `Enum`, `OneOf`, `List`, or your own
//! made with `Rule`; see `schema/rules.zig` for the contract) check themselves; `parse` reads JSON into the struct and checks every
//! rule, returning the value or a list of field errors; `parseQuery` does
//! the same for query strings. See `schema/`.

const rules = @import("schema/rules.zig");
const validate_ = @import("schema/validate.zig");
const parse_ = @import("schema/parse.zig");
const query_ = @import("schema/query.zig");

pub const StringRules = rules.StringRules;
pub const String = rules.String;
pub const IntRules = rules.IntRules;
pub const Int = rules.Int;
pub const FloatRules = rules.FloatRules;
pub const Float = rules.Float;
pub const Rule = rules.Rule;

const formats = @import("schema/formats.zig");
pub const Email = formats.Email;
pub const Url = formats.Url;
pub const UrlRules = formats.UrlRules;
pub const Uuid = formats.Uuid;

const choice = @import("schema/choice.zig");
pub const Enum = choice.Enum;
pub const OneOf = choice.OneOf;

const list = @import("schema/list.zig");
pub const List = list.List;
pub const ListRules = list.ListRules;

pub const FieldError = validate_.FieldError;
pub const validate = validate_.validate;
pub const max_errors = validate_.max_errors;
pub const max_depth = validate_.max_depth;
pub const max_key_len = validate_.max_key_len;

pub const Result = parse_.Result;
pub const parse = parse_.parse;
pub const parseQuery = query_.parseQuery;
pub const parseText = query_.parseValue;
