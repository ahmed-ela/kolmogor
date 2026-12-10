// Safari supplies a webpage rather than a public.url item on some iOS versions.
// Request only the origin. The action never reads form fields or browsing data.
var ExtensionPreprocessingJS = {
    run: function (arguments) {
        arguments.completionFunction({origin: window.location.origin});
    }
};
