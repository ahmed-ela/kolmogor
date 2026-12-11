//! Offline peer for tests and the standalone WebKit fixture only.
use crate::ceremony::Ceremony;
use crate::ceremony::{blob, field, int, map, text};
use p256::ecdsa::{Signature, SigningKey, signature::Signer};
use serde_cbor_2::{Value as C, from_slice, to_vec};
use sha2::{Digest, Sha256};

pub fn auth(rp: &str, flags: u8) -> Vec<u8> {
    let mut data = Sha256::digest(rp.as_bytes()).to_vec();
    data.extend([flags, 0, 0, 0, 0]);
    data
}
pub fn assertion(rp: &str, flags: u8, sig: Vec<u8>) -> C {
    map([
        (
            int(1),
            map([
                (text("type"), text("public-key")),
                (text("id"), C::Bytes(vec![7, 8])),
            ]),
        ),
        (int(2), C::Bytes(auth(rp, flags))),
        (int(3), C::Bytes(sig)),
        (int(4), map([(text("id"), C::Bytes(vec![1, 2, 3]))])),
    ])
}

pub fn reply(request: &Ceremony, key: &SigningKey) -> Vec<u8> {
    let rp = &request.rp;
    if request.create {
        let point = key.verifying_key().to_encoded_point(false);
        let cose = map([
            (int(1), int(2)),
            (int(3), int(-7)),
            (int(-1), int(1)),
            (int(-2), C::Bytes(point.x().unwrap().to_vec())),
            (int(-3), C::Bytes(point.y().unwrap().to_vec())),
        ]);
        let mut registration = auth(rp, 0x45);
        registration.extend([0xaa; 16]);
        registration.extend([0, 2, 7, 8]);
        registration.extend(to_vec(&cose).unwrap());
        to_vec(&map([(int(2), C::Bytes(registration))])).unwrap()
    } else {
        let command: C = from_slice(&request.command[1..]).unwrap();
        let hash = blob(field(&command, &int(2)), 32).unwrap();
        let sig: Signature = key.sign(&[auth(rp, 5), hash.to_vec()].concat());
        to_vec(&assertion(rp, 5, sig.to_der().as_bytes().to_vec())).unwrap()
    }
}
