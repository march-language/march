# Release package smoke programs use explicit capabilities

The compiler and Linux package smoke programs declare their console and TLS
authority with `needs`. They unwrap the capability results before printing or
matching, so they exercise the packaged compiler under the current entry-point
convention.
