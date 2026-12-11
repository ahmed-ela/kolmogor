use crate::ceremony::*;
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD as B64};
use p256::{
    ecdsa::{Signature, SigningKey, VerifyingKey, signature::Verifier},
    pkcs8::DecodePublicKey,
};
use rand_core::OsRng;
use serde_cbor_2::{Value as C, from_slice, to_vec};
use serde_json::{Value as J, json};
use sha2::{Digest, Sha256};
use webauthn_authenticator_rs::cable::fixture_roundtrip;

fn input(origin: &str, rp: &str, create: bool) -> J {
    let mut pk = if create {
        json!({"rp":{"id":rp,"name":"untrusted label"},"user":{"id":"AQID","name":"test","displayName":"Test"},
              "pubKeyCredParams":[{"type":"public-key","alg":-7}],"extensions":{"credProps":true}})
    } else {
        json!({"rpId":rp})
    };
    pk["challenge"] = json!(B64.encode([if create { 1u8 } else { 2 }; 32]));
    json!({"operation":if create {"create"} else {"get"}, "origin":origin,"publicKey":pk})
}
use crate::fixture::{self, assertion, auth};

#[test]
fn two_sites_register_then_verify_a_fresh_signed_assertion_over_hybrid() {
    for (origin, rp) in [
        ("https://login.example.org:8443", "example.org"),
        ("https://test.example.net", "test.example.net"),
    ] {
        let register = Ceremony::parse(&input(origin, rp, true).to_string()).unwrap();
        let command: C = from_slice(&register.command[1..]).unwrap();
        assert_eq!(
            field(field(&command, &int(2)).unwrap(), &text("name")),
            Some(&text(rp))
        );
        assert_eq!(
            field(field(&command, &int(7)).unwrap(), &text("rk")),
            Some(&C::Bool(true))
        );
        let key = SigningKey::random(&mut OsRng);
        let result = fixture::reply(&register, &key);
        let first = fixture_roundtrip(&register.command, &result).unwrap();
        assert!(first.starts_with("FIDO:/"));
        let created = register.response(&result).unwrap();
        assert_eq!(created["clientExtensionResults"]["credProps"]["rk"], true);
        let att: C =
            from_slice(&bytes(&created["response"]["attestationObject"], 1024).unwrap()).unwrap();
        assert_eq!(field(&att, &text("fmt")), Some(&text("none")));
        assert_eq!(
            blob(field(&att, &text("authData")), 1024).unwrap()[37..53],
            [0; 16]
        );
        let public = VerifyingKey::from_public_key_der(
            &bytes(&created["response"]["publicKey"], 256).unwrap(),
        )
        .unwrap();
        let get = Ceremony::parse(&input(origin, rp, false).to_string()).unwrap();
        let reply = fixture::reply(&get, &key);
        assert_ne!(first, fixture_roundtrip(&get.command, &reply).unwrap());
        let received = get.response(&reply).unwrap();
        assert_eq!(received["id"], created["id"]);
        let r = &received["response"];
        assert_eq!(r["userHandle"], "AQID");
        let client = bytes(&r["clientDataJSON"], 1024).unwrap();
        let parsed: J = serde_json::from_slice(&client).unwrap();
        assert_eq!(
            parsed,
            json!({"type":"webauthn.get","challenge":B64.encode([2u8;32]),"origin":origin,"crossOrigin":false})
        );
        let mut signed = bytes(&r["authenticatorData"], 1024).unwrap();
        signed.extend(Sha256::digest(client));
        let signature = Signature::from_der(&bytes(&r["signature"], 1024).unwrap()).unwrap();
        public.verify(&signed, &signature).unwrap();
        signed[40] ^= 1;
        assert!(public.verify(&signed, &signature).is_err());
    }
}

#[test]
fn rejects_unrelated_origins_private_suffixes_and_spoofed_inputs() {
    for (origin, rp) in [
        ("https://foo.github.io", "github.io"),
        ("https://user.foo.co.uk", "co.uk"),
        ("https://evil-example.org", "example.org"),
        ("https://example.org.evil.net", "example.org"),
        ("https://example.org@attacker.net", "attacker.net"),
        ("http://example.org", "example.org"),
        ("https://example.org/", "example.org"),
        ("https://127.0.0.1", "127.0.0.1"),
        ("https://example.org", ""),
        ("https://example.org", "org"),
        ("https://example.org", "example.org."),
    ] {
        for create in [true, false] {
            assert_eq!(
                Ceremony::parse(&input(origin, rp, create).to_string()).err(),
                Some(SECURITY)
            );
        }
    }
    let mut q = input("https://example.org", "example.org", false);
    q["clientDataHash"] = json!("spoofed");
    assert!(Ceremony::parse(&q.to_string()).is_err());
}

#[test]
fn rejects_wrong_rp_missing_verification_and_credentials_outside_allow_list() {
    let mut q = input("https://example.org", "example.org", false);
    let req = Ceremony::parse(&q.to_string()).unwrap();
    for (rp, flags) in [
        ("example.net", 5),
        ("example.org", 1),
        ("example.org", 4),
        ("example.org", 0x45),
    ] {
        assert!(
            req.response(&to_vec(&assertion(rp, flags, vec![1])).unwrap())
                .is_err()
        );
    }
    q["publicKey"]["allowCredentials"] = json!([{"id":"CAk","type":"public-key"}]);
    let restricted = Ceremony::parse(&q.to_string()).unwrap();
    let reply = to_vec(&assertion("example.org", 5, vec![1])).unwrap();
    assert!(restricted.response(&reply).is_err());
    let single = to_vec(&map([
        (int(2), C::Bytes(auth("example.org", 5))),
        (int(3), C::Bytes(vec![1])),
    ]))
    .unwrap();
    assert!(req.response(&single).is_err());
    assert_eq!(restricted.response(&single).unwrap()["id"], "CAk");
}

#[test]
fn fails_closed_on_invalid_and_unsupported_options() {
    let base = input("https://example.org", "example.org", true);
    for (key, value) in [
        (
            "authenticatorSelection",
            json!({"authenticatorAttachment":"platform"}),
        ),
        ("attestation", json!("enterprise")),
        ("extensions", json!({"payment":{"isPayment":true}})),
        (
            "pubKeyCredParams",
            json!([{"type":"public-key","alg":-257}]),
        ),
        ("challenge", json!("AQID")),
        (
            "excludeCredentials",
            json!([{"id":"%%%","type":"public-key"}]),
        ),
    ] {
        let mut q = base.clone();
        q["publicKey"][key] = value;
        assert!(Ceremony::parse(&q.to_string()).is_err());
    }
    let req = Ceremony::parse(&base.to_string()).unwrap();
    assert!(req.response(&[0; 65537]).is_err());
    assert!(req.response(&[0x80]).is_err());
}
