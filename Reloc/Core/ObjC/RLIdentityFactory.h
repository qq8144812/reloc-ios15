#import <Foundation/Foundation.h>
#import "RLMFiSigner.h"

NS_ASSUME_NONNULL_BEGIN

/// Builds a throw-away, self-signed P-256 identity so the iAP2 / MFi-v3 handshake can still
/// run when no Apple-issued MFi credentials are bundled with the app.
///
/// Why this exists: the shipped app gates every "Start Location" button on
/// `loadBundledMFiSigner() != nil`. If `Reloc/Resources/MFi/` is empty (which is the default
/// in source checkouts, because the credentials are git-ignored) that gate turns the whole
/// UI grey. A locally generated identity at least lets the accessory channel come up,
/// negotiate iAP2, answer the 0xAA00 / 0xAA02 challenge exchange, and produce real protocol
/// diagnostics instead of a dead button.
///
/// A self-signed certificate cannot satisfy `accessoryd`'s Apple-rooted MFi chain on a stock
/// device. On TrollStore / jailbroken installs (`platform-application`) the accessory
/// verification path is frequently relaxed and the identity is accepted as-is.
@interface RLIdentityFactory : NSObject

/// Generates a fresh P-256 key pair + self-signed X.509 certificate (v1, CN=Reloc Local
/// Identity) and wraps both in an `RLMFiSigner`. Returns nil only when the platform itself
/// refuses to create the key.
+ (nullable RLMFiSigner *)ephemeralSigner:(NSError * _Nullable * _Nullable)error;

/// Raw DER pieces. `outPKCS8` receives an unencrypted PKCS#8 PrivateKeyInfo.
+ (nullable NSData *)generateSelfSignedCertificateDER:(NSData * _Nullable * _Nullable)outPKCS8
                                               error:(NSError * _Nullable * _Nullable)error;

/// Caches one ephemeral signer per process so repeated session starts reuse the same
/// certificate instead of churning new identities.
+ (nullable RLMFiSigner *)sharedEphemeralSigner:(NSError * _Nullable * _Nullable)error;

@end

NS_ASSUME_NONNULL_END
