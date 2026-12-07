//! Encrypted credential vault storage and zeroized secret buffers.

pub const types = @import("types.zig");
pub const crypto = @import("crypto.zig");
pub const store = @import("store.zig");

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

test {
    _ = types;
    _ = crypto;
    _ = store;
}
