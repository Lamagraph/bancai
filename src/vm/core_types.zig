pub const CoreMode = enum { singleThread, multiThread };

pub const Error = error{
    NotSupported,
    CoreFailed,
};
