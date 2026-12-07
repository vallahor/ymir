//! Encrypted credential vault storage, zeroized secret buffers, and 2-layer redaction.

pub const types = @import("types.zig");
pub const crypto = @import("crypto.zig");
pub const store = @import("store.zig");
pub const redact = @import("redact.zig");

pub const VaultPurpose = types.VaultPurpose;
pub const OwnerKind = types.OwnerKind;
pub const FillPlacement = types.FillPlacement;
pub const PlacementSet = types.PlacementSet;
pub const SecretStrength = types.SecretStrength;
pub const EgressDecision = types.EgressDecision;
pub const RedactForm = types.RedactForm;
pub const HostRule = types.HostRule;
pub const SecretBuf = types.SecretBuf;
pub const MasterKey = crypto.MasterKey;
pub const AadFields = crypto.AadFields;
pub const SealedBox = crypto.SealedBox;
pub const VaultStore = store.VaultStore;
pub const CredentialMeta = store.CredentialMeta;
pub const PutInput = store.PutInput;
pub const PutReceipt = store.PutReceipt;
pub const REDACTED_MARKER = redact.REDACTED_MARKER;
pub const SecretInput = redact.SecretInput;
pub const Needle = redact.Needle;
pub const Redactor = redact.Redactor;
pub const StreamRedactor = redact.StreamRedactor;
pub const SinkWriter = redact.SinkWriter;
pub const CompressionKind = redact.CompressionKind;
pub const redact_slice = redact.redact_slice;
pub const redact_decoded_reader = redact.redact_decoded_reader;
pub const redact_decoded_slice = redact.redact_decoded_slice;
pub const unfold_http_headers = redact.unfold_http_headers;
pub const redact_http_headers = redact.redact_http_headers;

test {
    _ = types;
    _ = crypto;
    _ = store;
    _ = redact;
}
