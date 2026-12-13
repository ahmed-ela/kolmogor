import WebKit

/// Only the calling document receives WebKit's reply. Treat the entire message as untrusted.
/// The browser derives the origin from WKFrameInfo and checks the active document again at return.
enum PhonePasskeyScript {
    static let handler = "kolmogorPhonePasskey"
    // The page can forge every field of the public request, including a gesture flag.
    // Keep this channel in a separate WebKit world. Never transmit text or key values.
    @MainActor static let activationWorld = WKContentWorld.world(name: "kolmogor.passkey-activation")
    static let activationHandler = "kolmogorPasskeyActivation"
    static let activationSource = #"""
    (() => {
      if (window !== window.top || location.protocol !== 'https:' || !isSecureContext) return;
      const channel = window.webkit.messageHandlers.kolmogorPasskeyActivation;
      const record = event => {
        if (!event.isTrusted || !navigator.userActivation?.isActive || document.hidden) return;
        if (event.type === 'keydown' && (event.repeat || !['Enter', ' '].includes(event.key))) return;
        if (event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return;
        if (!event.composedPath().some(node => node instanceof Element &&
          node.matches('button, a[href], [role="button"], input[type="button"], input[type="submit"]'))) return;
        channel.postMessage(true).catch(() => {});
      };
      window.addEventListener('click', record, true);
      window.addEventListener('keydown', record, true);
    })();
    """#

    static let source = #"""
    (() => {
      'use strict';
      if (window !== window.top || location.protocol !== 'https:' || !isSecureContext) return;
      const channel = window.webkit?.messageHandlers?.kolmogorPhonePasskey;
      if (!channel) return;
      const post = channel.postMessage.bind(channel);
      const error = name => new DOMException("The passkey request could not be completed.", name);
      function encode(value) {
        let b;
        if (ArrayBuffer.isView(value)) b = new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
        else if (value instanceof ArrayBuffer) b = new Uint8Array(value);
        else throw new TypeError("Passkeys require a BufferSource");
        if (b.length > 4096) throw error("DataError");
        return btoa(String.fromCharCode(...b)).replace(/\+/g,'-').replace(/\//g,'_').replace(/=+$/,'');
      }
      function decode(s) {
        if (s == null) return null;
        const bytes = atob(s.replace(/-/g,'+').replace(/_/g,'/'));
        return Uint8Array.from(bytes, c => c.charCodeAt(0)).buffer;
      }
      const prop = (obj, key, value) => Object.defineProperty(obj,key,{value, configurable:true});
      const provide = (name, base) => {
        if (window[name]) return window[name];
        const ctor = class extends base { constructor() { throw new TypeError('Illegal constructor') } };
        prop(ctor,'name',name);
        prop(ctor.prototype,Symbol.toStringTag,name);
        prop(window,name,ctor);
        return ctor;
      };
      const CredentialClass = provide("PublicKeyCredential", window.Credential || Object);
      const Response = provide("AuthenticatorResponse", Object);
      const Registration = provide("AuthenticatorAttestationResponse", Response);
      const Assertion = provide("AuthenticatorAssertionResponse", Response);
      function credential(data, create) {
        const make = (proto, fields) => {
          const obj = Object.create(proto);
          for (const [name,value] of Object.entries(fields)) prop(obj,name,value);
          return obj;
        };
        const r = data.response;
        const response = make((create ? Registration : Assertion).prototype, {
          clientDataJSON: decode(r.clientDataJSON),
          ...(create ? {
            attestationObject:decode(r.attestationObject),
            getPublicKey:()=>decode(r.publicKey), getPublicKeyAlgorithm:()=>r.publicKeyAlgorithm,
            getAuthenticatorData:()=>decode(r.authenticatorData), getTransports:()=>[...r.transports]
          } : {
            authenticatorData:decode(r.authenticatorData), signature:decode(r.signature), userHandle:decode(r.userHandle)
          })
        });
        return make(CredentialClass.prototype, {
          id:data.id, rawId:decode(data.rawId), type:'public-key', response,
          authenticatorAttachment:data.authenticatorAttachment,
          getClientExtensionResults:()=>structuredClone(data.clientExtensionResults),
          toJSON:()=>structuredClone(data)
        });
      }
      const container = navigator.credentials || {};
      const proto = navigator.credentials ? Object.getPrototypeOf(container) : container;
      if (!navigator.credentials) prop(navigator,'credentials',container);
      if (!CredentialClass.isUserVerifyingPlatformAuthenticatorAvailable)
        prop(CredentialClass,'isUserVerifyingPlatformAuthenticatorAvailable',async()=>false);
      const capabilities = CredentialClass.getClientCapabilities?.bind(CredentialClass);
      prop(CredentialClass,'getClientCapabilities',async()=>({
        ...(capabilities ? await capabilities() : {}), hybridTransport:true
      }));
      for (const operation of ['create','get']) {
        const original = proto[operation];
        const create = operation === 'create';
        prop(proto,operation,async function(options) {
          const pk = options?.publicKey;
          if (this !== container || !pk || ['conditional','silent'].includes(options.mediation)
              || pk.authenticatorSelection?.authenticatorAttachment === 'platform'
              || options.password || options.identity || options.otp || options.digital || options.payment) {
            if (!original) throw error("NotSupportedError");
            return Reflect.apply(original,this,arguments);
          }
          const signal = options.signal;
          if (signal?.aborted) throw signal.reason;
          const id = crypto.randomUUID();
          const publicKey = {challenge:encode(pk.challenge), timeout:pk.timeout, extensions:pk.extensions};
          const descriptors = list => {
            if (list === undefined) return undefined;
            if (!Array.isArray(list) || list.length > 64) throw error("DataError");
            return list.map(d=>({type:d.type, id:encode(d.id)}));
          };
          if (create) {
            Object.assign(publicKey, {
              rp:{id:pk.rp.id}, user:{id:encode(pk.user.id), name:pk.user.name, displayName:pk.user.displayName},
              excludeCredentials:descriptors(pk.excludeCredentials), attestation:pk.attestation,
              pubKeyCredParams:pk.pubKeyCredParams, authenticatorSelection:pk.authenticatorSelection
            });
          } else Object.assign(publicKey,{rpId:pk.rpId,allowCredentials:descriptors(pk.allowCredentials)});
          const body = JSON.stringify({id,operation,publicKey});
          if (body.length > 65536) throw error("DataError");
          const cancel = () => { post(JSON.stringify({id,operation:'abort'})).catch(()=>{}); };
          signal?.addEventListener('abort',cancel,{once:true});
          window.addEventListener('pagehide',cancel,{once:true});
          try {
            if (signal?.aborted) throw signal.reason;
            const reply = await post(body);
            if (signal?.aborted) throw signal.reason;
            if (!reply?.credential) throw error(reply?.name || "NotAllowedError");
            return credential(reply.credential,create);
          } finally {
            signal?.removeEventListener('abort',cancel);
            window.removeEventListener('pagehide',cancel);
          }
        });
      }
    })();
    """#
}
