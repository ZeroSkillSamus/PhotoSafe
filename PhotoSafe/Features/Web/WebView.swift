//
//  WebView.swift
//  PhotoSafe
//
//  Created by Abraham Mitchell on 4/8/25.
//

import SwiftUI
import WebKit

struct WebView: UIViewRepresentable {
    var webViewModel: WebViewModel

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()

        let disableCallout = WKUserScript(
            source: "document.documentElement.style.webkitTouchCallout = 'none';",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        config.userContentController.addUserScript(disableCallout)

        config.websiteDataStore = webViewModel.enablePrivateBrowsing
            ? .nonPersistent()
            : .default()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = .audio
        
        // Disable geolocation
        let blockGeolocationScript = WKUserScript(
            source: """
                    (function() {
                    Object.defineProperty(navigator, 'geolocation', { get: function() { return undefined; } });
                    })();
                    """,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        config.userContentController.addUserScript(blockGeolocationScript)

        // Intercept fetch/XHR to capture video URLs before MSE consumes them.
        // MSE players also fetch many tiny media segments, so retain response
        // metadata and prefer manifests/full files over those chunks.
        let captureVideoURLsScript = WKUserScript(
            source: """
            (function() {
                var _captured = [];
                var _activeVideo = null;
                var _activeVideoAt = 0;
                var _nextVideoID = 1;
                window.__capturedVideoURLs = _captured;

                function videoID(video) {
                    if (!video) return null;
                    if (!video.__photosafeVideoID) {
                        video.__photosafeVideoID = 'photosafe-video-' + (_nextVideoID++);
                    }
                    return video.__photosafeVideoID;
                }

                document.addEventListener('play', function(event) {
                    if (event.target && event.target.nodeName === 'VIDEO') {
                        _activeVideo = event.target;
                        _activeVideoAt = Date.now();
                        videoID(_activeVideo);
                    }
                }, true);

                function isVideoURL(url) {
                    return url && (
                        url.includes('.m3u8') ||
                        url.includes('.mpd') ||
                        url.includes('video.twimg.com') ||
                        url.includes('/video/') ||
                        url.includes('.mp4') ||
                        url.includes('.m4s') ||
                        url.includes('.ts')
                    );
                }

                function classifyVideoURL(url) {
                    try {
                        var parsed = new URL(url, window.location.href);
                        var path = parsed.pathname.toLowerCase();
                        var pathParts = path.split('/');
                        var isManifest = path.endsWith('.m3u8') || path.endsWith('.mpd');
                        var isMP4 = path.endsWith('.mp4');
                        var isSubtitle = path.includes('/subtitles/') ||
                            pathParts.some(function(part) {
                                return part.charAt(0) === 's' && part.length > 1 &&
                                    !isNaN(Number(part.slice(1)));
                            }) ||
                            parsed.searchParams.get('type') === 'subtitle' ||
                            parsed.searchParams.get('track') === 'subtitle';
                        var isSegmentExtension = path.endsWith('.m4s') || path.endsWith('.ts') ||
                            path.endsWith('.cmfv') || path.endsWith('.cmfa');
                        var hasSegmentPath = pathParts.some(function(part) {
                            return part.startsWith('segment') ||
                                part.startsWith('chunk') ||
                                part.startsWith('fragment') ||
                                part.startsWith('frag') ||
                                part.startsWith('seg-') ||
                                part.startsWith('seg_') ||
                                part.startsWith('media-') ||
                                part.startsWith('media_');
                        });
                        var hasByteRange = parsed.searchParams.has('range') ||
                            parsed.searchParams.has('bytestart') ||
                            parsed.searchParams.has('byteend');
                        return {
                            isManifest: isManifest,
                            isMP4: isMP4,
                            isSubtitle: isSubtitle,
                            isSegment: !isManifest && (isSegmentExtension || hasSegmentPath || hasByteRange)
                        };
                    } catch (_) {
                        return { isManifest: false, isMP4: false, isSubtitle: false, isSegment: true };
                    }
                }

                function recordVideoURL(url, responseMetadata) {
                    if (!url || !url.startsWith('http') || !isVideoURL(url)) return;

                    var classification = classifyVideoURL(url);
                    var contentLength = responseMetadata && responseMetadata.contentLength
                        ? Number(responseMetadata.contentLength)
                        : null;
                    var contentRange = responseMetadata ? responseMetadata.contentRange : null;
                    var contentType = responseMetadata ? responseMetadata.contentType : null;
                    var isAuthoritative = !!(responseMetadata && responseMetadata.authoritative);
                    var bitrate = responseMetadata && responseMetadata.bitrate
                        ? Number(responseMetadata.bitrate)
                        : 0;
                    var isTinyResponse = contentLength !== null && contentLength > 0 && contentLength < 262144;
                    var isSubtitleResponse = classification.isSubtitle ||
                        (contentType && contentType.toLowerCase().includes('text/vtt'));
                    // A Twitter MP4 is commonly fetched through byte ranges by MSE.
                    // The URL still identifies the complete file, so a partial WebKit
                    // response must not disqualify an otherwise clean MP4 URL.
                    var isSegment = classification.isSegment ||
                        (!classification.isManifest && !classification.isMP4 &&
                            (!!contentRange || isTinyResponse));

                    var score = 20;
                    if (classification.isManifest) score = url.toLowerCase().includes('.m3u8') ? 100 : 95;
                    else if (classification.isMP4) score = 70;
                    else if (url.includes('video.twimg.com')) score = 65;
                    else if (url.includes('/video/')) score = 50;
                    if (isAuthoritative && classification.isManifest) score = 220;
                    else if (isAuthoritative && classification.isMP4) {
                        score = 180 + Math.min(Math.floor(bitrate / 100000), 30);
                    }
                    if (isSegment || isSubtitleResponse) score = -1;

                    var activeVideoID = Date.now() - _activeVideoAt < 20000
                        ? videoID(_activeVideo)
                        : null;

                    var existing = _captured.find(function(item) { return item.url === url; });
                    if (existing) {
                        if (existing.isAuthoritative && !isAuthoritative) {
                            score = existing.score;
                            isSegment = existing.isSegment;
                            isSubtitleResponse = existing.isSubtitle;
                        }
                        existing.score = score;
                        existing.isSegment = isSegment;
                        existing.isSubtitle = isSubtitleResponse;
                        existing.isAuthoritative = existing.isAuthoritative || isAuthoritative;
                        existing.bitrate = Math.max(existing.bitrate || 0, bitrate);
                        existing.contentLength = contentLength;
                        existing.contentRange = contentRange;
                        existing.contentType = contentType;
                        existing.capturedAt = Date.now();
                        if (activeVideoID) existing.videoID = activeVideoID;
                    } else {
                        _captured.push({
                            url: url,
                            score: score,
                            isSegment: isSegment,
                            isSubtitle: isSubtitleResponse,
                            isAuthoritative: isAuthoritative,
                            bitrate: bitrate,
                            contentLength: contentLength,
                            contentRange: contentRange,
                            contentType: contentType,
                            videoID: activeVideoID,
                            capturedAt: Date.now()
                        });
                    }

                    _captured.sort(function(a, b) {
                        return b.score - a.score || b.capturedAt - a.capturedAt;
                    });
                    if (_captured.length > 40) _captured.length = 40;
                }

                function identityTokenWeights(contextValues) {
                    var weights = {};
                    (contextValues || []).forEach(function(context) {
                        if (!context || !context.value) return;
                        var matches = String(context.value).match(/[0-9]{8,}/g) || [];
                        matches.forEach(function(token) {
                            weights[token] = Math.max(weights[token] || 0, context.weight || 1);
                        });
                    });
                    return weights;
                }

                function bestCapturedVideoURL(video, contextValues) {
                    var candidates = _captured.filter(function(item) {
                        return item.score > 0 && !item.isSegment;
                    });
                    if (candidates.length === 0) return null;
                    if (candidates.length === 1) return candidates[0].url;

                    var targetVideoID = videoID(video);
                    var tokenWeights = identityTokenWeights(contextValues);
                    var best = null;
                    var bestScore = -1;
                    var bestHasAssociation = false;

                    for (var i = 0; i < _captured.length; i++) {
                        var item = _captured[i];
                        if (item.score <= 0 || item.isSegment) continue;

                        var score = item.score;
                        var associated = false;
                        if (targetVideoID && item.videoID === targetVideoID) {
                            score += 5000;
                            associated = true;
                        }

                        var itemTokens = item.url.match(/[0-9]{8,}/g) || [];
                        itemTokens.forEach(function(token) {
                            if (tokenWeights[token]) {
                                score += 300 * tokenWeights[token];
                                associated = true;
                            }
                        });

                        if (!best || score > bestScore) {
                            best = item;
                            bestScore = score;
                            bestHasAssociation = associated;
                        }
                    }

                    // With multiple videos, returning no URL is safer than silently
                    // downloading a different post's video.
                    return bestHasAssociation && best ? best.url : null;
                }

                window.__bestCapturedVideoURL = bestCapturedVideoURL;

                function captureVideoVariants(value, depth, state) {
                    if (!value || depth > 20 || state.visited > 20000) return;
                    state.visited++;

                    if (Array.isArray(value)) {
                        value.forEach(function(item) {
                            captureVideoVariants(item, depth + 1, state);
                        });
                        return;
                    }
                    if (typeof value !== 'object') return;

                    if (Array.isArray(value.variants)) {
                        value.variants.forEach(function(variant) {
                            if (!variant || typeof variant.url !== 'string') return;
                            var type = String(variant.content_type || variant.contentType || '').toLowerCase();
                            if (type.includes('video/mp4') || type.includes('mpegurl') ||
                                variant.url.includes('.m3u8') || variant.url.includes('.mpd')) {
                                recordVideoURL(variant.url, {
                                    authoritative: true,
                                    bitrate: variant.bitrate || variant.bit_rate || 0,
                                    contentType: type
                                });
                            }
                        });
                    }

                    Object.keys(value).forEach(function(key) {
                        captureVideoVariants(value[key], depth + 1, state);
                    });
                }

                function inspectJSONResponse(response, responseURL, contentType) {
                    if (!response || (!String(contentType || '').toLowerCase().includes('json') &&
                        !String(responseURL || '').includes('/graphql/'))) return;
                    try {
                        response.clone().json().then(function(json) {
                            captureVideoVariants(json, 0, { visited: 0 });
                        }).catch(function() {});
                    } catch (_) {}
                }

                var _fetch = window.fetch;
                window.fetch = function() {
                    var input = arguments[0];
                    var url = typeof input === 'string' ? input : (input && input.url ? input.url : null);
                    recordVideoURL(url, null);
                    return _fetch.apply(this, arguments).then(function(response) {
                        var responseURL = response.url || url;
                        try {
                            recordVideoURL(responseURL, {
                                contentLength: response.headers.get('Content-Length'),
                                contentRange: response.headers.get('Content-Range'),
                                contentType: response.headers.get('Content-Type')
                            });
                            inspectJSONResponse(response, responseURL, response.headers.get('Content-Type'));
                        } catch (_) {}
                        return response;
                    });
                };

                var _open = XMLHttpRequest.prototype.open;
                XMLHttpRequest.prototype.open = function(method, url) {
                    if (typeof url === 'string') {
                        recordVideoURL(url, null);
                        this.addEventListener('load', function() {
                            try {
                                recordVideoURL(this.responseURL || url, {
                                    contentLength: this.getResponseHeader('Content-Length'),
                                    contentRange: this.getResponseHeader('Content-Range'),
                                    contentType: this.getResponseHeader('Content-Type')
                                });
                                var xhrContentType = this.getResponseHeader('Content-Type') || '';
                                if (xhrContentType.toLowerCase().includes('json')) {
                                    var json = this.responseType === 'json'
                                        ? this.response
                                        : JSON.parse(this.responseText);
                                    captureVideoVariants(json, 0, { visited: 0 });
                                }
                            } catch (_) {}
                        }, { once: true });
                    }
                    return _open.apply(this, arguments);
                };
            })();
            """,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        config.userContentController.addUserScript(captureVideoURLsScript)

        let longPressScript = WKUserScript(
            source: """
            (function() {
                var longPressTimer = null;
                var DURATION = 1000;

                function attachLongPress(img) {
                    img.addEventListener('touchstart', function(e) {
                        var src = img.src || img.currentSrc;
                        if (!src) return;
                        longPressTimer = setTimeout(function() {
                            window.webkit.messageHandlers.imageLongPress.postMessage({ src: src, type: 'image' });
                        }, DURATION);
                    }, { passive: true });
                    img.addEventListener('touchend', function() { clearTimeout(longPressTimer); });
                    img.addEventListener('touchmove', function() { clearTimeout(longPressTimer); });
                }

                document.querySelectorAll('img').forEach(attachLongPress);

                new MutationObserver(function(mutations) {
                    mutations.forEach(function(mutation) {
                        mutation.addedNodes.forEach(function(node) {
                            if (node.nodeName === 'IMG') { attachLongPress(node); }
                            if (node.querySelectorAll) { node.querySelectorAll('img').forEach(attachLongPress); }
                        });
                    });
                }).observe(document.body, { childList: true, subtree: true });

                function addContextValue(values, value, weight) {
                    if (value && typeof value === 'string') {
                        values.push({ value: value, weight: weight });
                    }
                }

                function collectVideoContext(video, path) {
                    var values = [];
                    addContextValue(values, video.poster, 10);
                    addContextValue(values, video.currentSrc, 10);
                    addContextValue(values, video.src, 10);

                    var contextAttrs = ['src', 'poster', 'href', 'hls-url', 'data-hls-url',
                        'data-src', 'data-video-src', 'packaged-media-json'];
                    for (var i = 0; i < path.length; i++) {
                        var pathElement = path[i];
                        if (!pathElement || !pathElement.getAttribute) continue;
                        for (var j = 0; j < contextAttrs.length; j++) {
                            addContextValue(values, pathElement.getAttribute(contextAttrs[j]), 6);
                        }
                    }

                    var article = video.closest ? video.closest('article') : null;
                    if (article) {
                        var media = article.querySelectorAll('video, img, source, a[href]');
                        for (var k = 0; k < media.length && k < 80; k++) {
                            addContextValue(values, media[k].currentSrc, 1);
                            addContextValue(values, media[k].src, 1);
                            addContextValue(values, media[k].poster, 1);
                            addContextValue(values, media[k].href, 1);
                        }
                    }
                    return values;
                }

                function isSubtitleVideoURL(value) {
                    try {
                        var parsed = new URL(value, window.location.href);
                        var parts = parsed.pathname.toLowerCase().split('/');
                        return parsed.pathname.toLowerCase().includes('/subtitles/') ||
                            parts.some(function(part) {
                                return part.charAt(0) === 's' && part.length > 1 &&
                                    !isNaN(Number(part.slice(1)));
                            }) ||
                            parsed.searchParams.get('type') === 'subtitle' ||
                            parsed.searchParams.get('track') === 'subtitle';
                    } catch (_) {
                        return false;
                    }
                }

                // Resolve a real http/https URL from the pressed video element.
                function resolveVideoSrc(video, path) {
                    var src = video.currentSrc || video.src;
                    if (src && !src.startsWith('blob:') && !isSubtitleVideoURL(src)) return src;

                    // Check <source> children
                    var sources = video.querySelectorAll('source');
                    for (var i = 0; i < sources.length; i++) {
                        var s = sources[i].src;
                        if (s && !s.startsWith('blob:') && !isSubtitleVideoURL(s)) return s;
                    }

                    // Scan composedPath — already pierces shadow DOM, includes shreddit-player wrapper
                    var videoAttrs = ['src', 'hls-url', 'data-hls-url', 'data-src', 'data-video-src', 'packaged-media-json'];
                    for (var i = 0; i < path.length; i++) {
                        var el = path[i];
                        if (!el || !el.getAttribute) continue;
                        for (var j = 0; j < videoAttrs.length; j++) {
                            var val = el.getAttribute(videoAttrs[j]);
                            if (!val) continue;
                            // packaged-media-json is a JSON blob — prefer its adaptive manifest.
                            if (val.charAt(0) === '{') {
                                try {
                                    var m = JSON.stringify(JSON.parse(val)).match(/"(https?:[^"]+\\.(?:m3u8|mpd)[^"]*)"/);
                                    if (m && !isSubtitleVideoURL(m[1])) return m[1];
                                } catch(e) {}
                            }
                            if (!val.startsWith('blob:') && !isSubtitleVideoURL(val) &&
                                (val.startsWith('http') || val.includes('.m3u8') || val.includes('.mpd'))) return val;
                        }
                    }

                    // MSE fallback: associate the captured source with this element by
                    // playback ownership and media IDs shared with its Twitter poster.
                    if (window.__bestCapturedVideoURL) {
                        return window.__bestCapturedVideoURL(video, collectVideoContext(video, path));
                    }

                    return null;
                }

                function videoAtPoint(x, y) {
                    var videos = document.querySelectorAll('video');
                    var match = null;
                    var matchArea = Infinity;
                    for (var i = 0; i < videos.length; i++) {
                        var rect = videos[i].getBoundingClientRect();
                        if (x < rect.left || x > rect.right || y < rect.top || y > rect.bottom) continue;
                        var area = Math.max(rect.width * rect.height, 1);
                        if (area < matchArea) {
                            match = videos[i];
                            matchArea = area;
                        }
                    }
                    return match;
                }

                // Video detection — use the composed path or the video directly beneath the touch.
                var videoTimer = null;
                document.addEventListener('touchstart', function(e) {
                    clearTimeout(videoTimer);
                    var path = e.composedPath ? e.composedPath() : [];
                    var video = null;

                    // Pass 1: composedPath (handles shadow DOM)
                    for (var i = 0; i < path.length; i++) {
                        if (path[i].nodeName === 'VIDEO') { video = path[i]; break; }
                    }

                    // Pass 2: geometric hit-test (handles player controls and overlay divs).
                    if (!video && e.touches && e.touches[0]) {
                        video = videoAtPoint(e.touches[0].clientX, e.touches[0].clientY);
                    }

                    if (!video) return;
                    videoTimer = setTimeout(function() {
                        var src = resolveVideoSrc(video, path);
                        if (!src) return;
                        window.webkit.messageHandlers.imageLongPress.postMessage({ src: src, type: 'video' });
                    }, DURATION);
                }, { passive: true, capture: true });
                document.addEventListener('touchend', function() { clearTimeout(videoTimer); }, { capture: true });
                document.addEventListener('touchmove', function() { clearTimeout(videoTimer); }, { passive: true, capture: true });
                document.addEventListener('touchcancel', function() { clearTimeout(videoTimer); }, { capture: true });
            })();
            """,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: false
        )
        config.userContentController.addUserScript(longPressScript)
        config.userContentController.add(context.coordinator, name: "imageLongPress")

        let view = WKWebView(frame: .zero, configuration: config)

        view.addObserver(context.coordinator, forKeyPath: "estimatedProgress", options: .new, context: nil)
        view.addObserver(context.coordinator, forKeyPath: "URL", options: .new, context: nil)

        view.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"

        self.webViewModel.load(view)
        webViewModel.webView = view
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator

        return view
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "imageLongPress")
        uiView.removeObserver(coordinator, forKeyPath: "estimatedProgress")
        uiView.removeObserver(coordinator, forKeyPath: "URL")
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        if uiView.url == nil,
           !webViewModel.isNavigating {
            self.webViewModel.load(uiView)
        }

        if uiView.url != webViewModel.currentUrl {
            webViewModel.update(currentUrl: uiView.url)
        }
    }

    class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler, WKUIDelegate {
        var parent: WebView

        init(parent: WebView) {
            self.parent = parent
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "imageLongPress",
                  let body = message.body as? [String: Any],
                  let src = body["src"] as? String,
                  let url = URL(string: src),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "https" || scheme == "http" else { return }
            let mediaType = (body["type"] as? String) == "video" ? WebMediaType.video : WebMediaType.image
            parent.webViewModel.pendingImageURL = ImageURLItem(url: src, mediaType: mediaType)
        }

        override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
            guard let webView = object as? WKWebView else { return }
            if keyPath == "estimatedProgress" {
                parent.webViewModel.progress = webView.estimatedProgress
            } else if keyPath == "URL" {
                parent.webViewModel.update(currentUrl: webView.url)
            }
        }

        // If a website wants mic/camera access auto block it 
        func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
            decisionHandler(.deny)
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            guard navigationAction.navigationType == .linkActivated else {
                return nil
            }
            if let url = navigationAction.request.url {
                webView.load(URLRequest(url: url))
            }
            return nil
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }

            let urlString = url.absoluteString

            if urlString.contains("x-safari-https://") {
                decisionHandler(.cancel)
                return
            }

            if let scheme = url.scheme?.lowercased(),
               scheme != "http" && scheme != "https" {
                decisionHandler(.cancel)
                return
            }

            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.webViewModel.update(isLoading: false, isNavigating: false)
            parent.webViewModel.update(currentUrl: webView.url)

            let preventEscapeScript = """
            (function() {
                const originalAssign = window.location.assign;
                const originalReplace = window.location.replace;
                const originalOpen = window.open;

                window.location.assign = function(url) {
                    if (url && url.toString().includes('x-safari-https')) { return; }
                    return originalAssign.call(this, url);
                };

                window.location.replace = function(url) {
                    if (url && url.toString().includes('x-safari-https')) { return; }
                    return originalReplace.call(this, url);
                };

                window.open = function(url) {
                    if (url && url.toString().includes('x-safari-https')) { return null; }
                    return originalOpen.call(this, url);
                };

                document.addEventListener('click', function(e) {
                    let target = e.target.closest('a');
                    if (target && target.href && target.href.includes('x-safari-https')) {
                        e.preventDefault();
                        e.stopPropagation();
                        return false;
                    }
                }, true);
            })();
            """

            webView.evaluateJavaScript(preventEscapeScript, completionHandler: nil)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.webViewModel.update(isLoading: true)
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {}

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
            if (error as NSError).code == NSURLErrorCancelled {
                parent.webViewModel.update(isLoading: false)
                parent.webViewModel.update(currentUrl: webView.url)
            } else if (error as NSError).domain == "WebKitErrorDomain" && (error as NSError).code == 102 {
                parent.webViewModel.update(isLoading: false)
            } else {
                parent.webViewModel.update(isLoading: false, error: error)
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code == NSURLErrorCancelled {
                parent.webViewModel.update(isLoading: false)
            } else if (error as NSError).domain == "WebKitErrorDomain" && (error as NSError).code == 102 {
                parent.webViewModel.update(isLoading: false)
            } else {
                parent.webViewModel.update(isLoading: false, error: error)
            }
            parent.webViewModel.update(currentUrl: parent.webViewModel.currentUrl)
        }
    }
}
