//! Encrypted credential vault storage, zeroized secret buffers, and 2-layer redaction.

pub const types = @import("types.zig");
pub const crypto = @import("crypto.zig");
pub const store = @import("store.zig");
pub const redact = @import("redact.zig");
pub const handles = @import("handles.zig");
pub const egress = @import("egress.zig");
pub const grants = @import("grants.zig");
pub const cli = @import("cli.zig");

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

pub const HANDLE_PREFIX = handles.HANDLE_PREFIX;
pub const HANDLE_TEXT_BYTES = handles.HANDLE_TEXT_BYTES;
pub const AccessDecision = handles.AccessDecision;
pub const HandleText = handles.HandleText;
pub const OpaqueHandle = handles.OpaqueHandle;
pub const HandleTable = handles.HandleTable;
pub const Scheme = egress.Scheme;
pub const RedirectBehavior = egress.RedirectBehavior;
pub const AnsweredBy = egress.AnsweredBy;
pub const ApprovalChoice = egress.ApprovalChoice;
pub const ApprovalVerdict = egress.ApprovalVerdict;
pub const ApprovalAnswer = egress.ApprovalAnswer;
pub const ApprovalCard = egress.ApprovalCard;
pub const TargetEndpoint = egress.TargetEndpoint;
pub const InjectionSpec = egress.InjectionSpec;
pub const PreparedEgress = egress.PreparedEgress;
pub const CredentialGrant = grants.CredentialGrant;
pub const OwnedGrant = grants.OwnedGrant;
pub const RootGrantInput = grants.RootGrantInput;
pub const DelegateGrantInput = grants.DelegateGrantInput;
pub const GrantScope = grants.GrantScope;
pub const EffectiveGrant = grants.EffectiveGrant;
pub const VaultBaseline = grants.VaultBaseline;
pub const ParentLookup = grants.ParentLookup;
pub const RunTableLookup = grants.RunTableLookup;

test {
    _ = types;
    _ = crypto;
    _ = store;
    _ = redact;
    _ = handles;
    _ = egress;
    _ = grants;
    _ = cli;
}
