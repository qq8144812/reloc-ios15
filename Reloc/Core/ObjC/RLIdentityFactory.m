#import "RLIdentityFactory.h"
#import "RLASN1DER.h"
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>

// ---------------------------------------------------------------------------
// Minimal DER encoder
// ---------------------------------------------------------------------------

static NSData *RLDEREncodeLength(NSUInteger length) {
    uint8_t buffer[9];
    if (length < 0x80) {
        buffer[0] = (uint8_t)length;
        return [NSData dataWithBytes:buffer length:1];
    }
    uint8_t digits[8];
    NSUInteger count = 0;
    NSUInteger value = length;
    while (value > 0) {
        digits[count++] = (uint8_t)(value & 0xFF);
        value >>= 8;
    }
    buffer[0] = (uint8_t)(0x80 | count);
    for (NSUInteger i = 0; i < count; i++) {
        buffer[1 + i] = digits[count - 1 - i];
    }
    return [NSData dataWithBytes:buffer length:1 + count];
}

static NSData *RLDEREncodeTLV(uint8_t tag, NSData *content) {
    NSMutableData *out = [NSMutableData dataWithCapacity:content.length + 6];
    [out appendBytes:&tag length:1];
    [out appendData:RLDEREncodeLength(content.length)];
    [out appendData:content];
    return out;
}

static NSData *RLDEREncodeSequence(NSArray<NSData *> *items) {
    NSMutableData *body = [NSMutableData data];
    for (NSData *item in items) {
        [body appendData:item];
    }
    return RLDEREncodeTLV(0x30, body);
}

static NSData *RLDEREncodeSet(NSArray<NSData *> *items) {
    NSMutableData *body = [NSMutableData data];
    for (NSData *item in items) {
        [body appendData:item];
    }
    return RLDEREncodeTLV(0x31, body);
}

static NSData *RLDEREncodeIntegerSmall(uint8_t value) {
    uint8_t byte = value;
    return RLDEREncodeTLV(0x02, [NSData dataWithBytes:&byte length:1]);
}

static NSData *RLDEREncodePositiveInteger(NSData *bigEndian) {
    const uint8_t *bytes = bigEndian.bytes;
    NSUInteger offset = 0;
    while (offset + 1 < bigEndian.length && bytes[offset] == 0x00) {
        offset++;
    }
    NSMutableData *content = [NSMutableData data];
    if (bigEndian.length > offset && (bytes[offset] & 0x80) != 0) {
        uint8_t zero = 0x00;
        [content appendBytes:&zero length:1];
    }
    [content appendBytes:bytes + offset length:bigEndian.length - offset];
    return RLDEREncodeTLV(0x02, content);
}

static NSData *RLDEREncodeOID(const uint8_t *bytes, NSUInteger length) {
    return RLDEREncodeTLV(0x06, [NSData dataWithBytes:bytes length:length]);
}

static NSData *RLDEREncodeBitString(NSData *payload) {
    NSMutableData *content = [NSMutableData dataWithCapacity:payload.length + 1];
    uint8_t unusedBits = 0x00;
    [content appendBytes:&unusedBits length:1];
    [content appendData:payload];
    return RLDEREncodeTLV(0x03, content);
}

static NSData *RLDEREncodeOctetString(NSData *payload) {
    return RLDEREncodeTLV(0x04, payload);
}

static NSData *RLDEREncodeUTCTime(NSString *value) {
    NSData *ascii = [value dataUsingEncoding:NSASCIIStringEncoding];
    return RLDEREncodeTLV(0x17, ascii);
}

// ---------------------------------------------------------------------------
// Fixed OIDs
// ---------------------------------------------------------------------------

// 1.2.840.10045.2.1 id-ecPublicKey
static const uint8_t kRLOIDECPublicKey[] = {0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01};
// 1.2.840.10045.3.1.7 prime256v1
static const uint8_t kRLOIDPrime256v1[] = {0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07};
// 1.2.840.10045.4.3.2 ecdsa-with-SHA256
static const uint8_t kRLOIDECDSAWithSHA256[] = {0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02};
// 2.5.4.3 commonName
static const uint8_t kRLOIDCommonName[] = {0x55, 0x04, 0x03};

static NSError *RLIdentityError(NSString *message) {
    return [NSError errorWithDomain:RLErrorDomain
                               code:RLErrorInvalidIdentity
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

static NSData *RLAlgorithmIdentifierEC(void) {
    return RLDEREncodeSequence(@[
        RLDEREncodeOID(kRLOIDECPublicKey, sizeof(kRLOIDECPublicKey)),
        RLDEREncodeOID(kRLOIDPrime256v1, sizeof(kRLOIDPrime256v1)),
    ]);
}

static NSData *RLAlgorithmIdentifierECDSA(void) {
    return RLDEREncodeSequence(@[
        RLDEREncodeOID(kRLOIDECDSAWithSHA256, sizeof(kRLOIDECDSAWithSHA256)),
    ]);
}

static NSData *RLDistinguishedName(NSString *commonName) {
    NSData *value = [commonName dataUsingEncoding:NSUTF8StringEncoding];
    NSData *attribute = RLDEREncodeSequence(@[
        RLDEREncodeOID(kRLOIDCommonName, sizeof(kRLOIDCommonName)),
        RLDEREncodeTLV(0x0C, value), // UTF8String
    ]);
    return RLDEREncodeSequence(@[ RLDEREncodeSet(@[ attribute ]) ]);
}

@implementation RLIdentityFactory

+ (nullable RLMFiSigner *)ephemeralSigner:(NSError **)error {
    NSData *pkcs8 = nil;
    NSData *certificateDER = [self generateSelfSignedCertificateDER:&pkcs8 error:error];
    if (!certificateDER || !pkcs8) {
        return nil;
    }
    NSError *signerError = nil;
    RLMFiSigner *signer = [[RLMFiSigner alloc] initWithCertificateData:certificateDER
                                                        privateKeyData:pkcs8
                                                                 error:&signerError];
    if (!signer && error) {
        *error = signerError ?: RLIdentityError(@"Generated identity failed self-verification");
    }
    return signer;
}

+ (nullable RLMFiSigner *)sharedEphemeralSigner:(NSError **)error {
    static RLMFiSigner *shared;
    static dispatch_once_t onceToken;
    static NSError *sharedError;
    dispatch_once(&onceToken, ^{
        NSError *inner = nil;
        shared = [self ephemeralSigner:&inner];
        sharedError = inner;
    });
    if (!shared && error) {
        *error = sharedError;
    }
    return shared;
}

+ (nullable NSData *)generateSelfSignedCertificateDER:(NSData **)outPKCS8 error:(NSError **)error {
    NSDictionary *attributes = @{
        (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeECSECPrimeRandom,
        (__bridge id)kSecAttrKeySizeInBits: @256,
    };
    CFErrorRef keyError = NULL;
    SecKeyRef privateKey = SecKeyCreateRandomKey((__bridge CFDictionaryRef)attributes, &keyError);
    if (!privateKey) {
        if (error) {
            *error = CFBridgingRelease(keyError) ?: RLIdentityError(@"SecKeyCreateRandomKey failed");
        } else if (keyError) {
            CFRelease(keyError);
        }
        return nil;
    }
    NSData *x963 = CFBridgingRelease(SecKeyCopyExternalRepresentation(privateKey, NULL));
    // ANSI X9.63 private key: 0x04 || X(32) || Y(32) || D(32)
    if (x963.length != 97 || ((const uint8_t *)x963.bytes)[0] != 0x04) {
        CFRelease(privateKey);
        if (error) *error = RLIdentityError(@"Unexpected P-256 key export length");
        return nil;
    }
    const uint8_t *x963Bytes = x963.bytes;
    NSData *publicPoint = [NSData dataWithBytes:x963Bytes length:65];
    NSData *scalar = [NSData dataWithBytes:x963Bytes + 65 length:32];

    // SEC1 ECPrivateKey
    NSData *sec1 = RLDEREncodeSequence(@[
        RLDEREncodeIntegerSmall(1),
        RLDEREncodeOctetString(scalar),
        RLDEREncodeTLV(0xA0, RLDEREncodeOID(kRLOIDPrime256v1, sizeof(kRLOIDPrime256v1))),
        RLDEREncodeTLV(0xA1, RLDEREncodeBitString(publicPoint)),
    ]);

    // PKCS#8 PrivateKeyInfo
    NSData *pkcs8 = RLDEREncodeSequence(@[
        RLDEREncodeIntegerSmall(0),
        RLAlgorithmIdentifierEC(),
        RLDEREncodeOctetString(sec1),
    ]);

    // TBSCertificate (v1: version field omitted, no extensions -> never a CA)
    uint8_t serialBytes[8];
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(serialBytes), serialBytes) != errSecSuccess) {
        for (NSUInteger i = 0; i < sizeof(serialBytes); i++) serialBytes[i] = (uint8_t)(i * 31 + 7);
    }
    serialBytes[0] = (uint8_t)(serialBytes[0] & 0x7F); // keep positive
    if (serialBytes[0] == 0) serialBytes[0] = 0x01;
    NSData *serial = [NSData dataWithBytes:serialBytes length:sizeof(serialBytes)];

    NSString *commonName = @"Reloc Local Identity";
    NSData *subject = RLDistinguishedName(commonName);

    // Validity window is deliberately wide: 2020-01-01 .. 2049-12-31.
    NSData *validity = RLDEREncodeSequence(@[
        RLDEREncodeUTCTime(@"200101000000Z"),
        RLDEREncodeUTCTime(@"491231235959Z"),
    ]);

    NSData *subjectPublicKeyInfo = RLDEREncodeSequence(@[
        RLAlgorithmIdentifierEC(),
        RLDEREncodeBitString(publicPoint),
    ]);

    NSData *tbsCertificate = RLDEREncodeSequence(@[
        RLDEREncodePositiveInteger(serial),
        RLAlgorithmIdentifierECDSA(),
        subject,
        validity,
        subject,
        subjectPublicKeyInfo,
    ]);

    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(tbsCertificate.bytes, (CC_LONG)tbsCertificate.length, digest);
    NSData *digestData = [NSData dataWithBytes:digest length:sizeof(digest)];

    CFErrorRef signError = NULL;
    NSData *signatureDER = CFBridgingRelease(SecKeyCreateSignature(privateKey,
                                                                   kSecKeyAlgorithmECDSASignatureDigestX962SHA256,
                                                                   (__bridge CFDataRef)digestData,
                                                                   &signError));
    CFRelease(privateKey);
    if (!signatureDER) {
        if (error) {
            *error = CFBridgingRelease(signError) ?: RLIdentityError(@"Self-signing failed");
        } else if (signError) {
            CFRelease(signError);
        }
        return nil;
    }

    NSData *certificate = RLDEREncodeSequence(@[
        tbsCertificate,
        RLAlgorithmIdentifierECDSA(),
        RLDEREncodeBitString(signatureDER),
    ]);

    if (outPKCS8) {
        *outPKCS8 = pkcs8;
    }
    return certificate;
}

@end
