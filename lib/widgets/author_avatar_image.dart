import 'package:cached_network_image/cached_network_image.dart';
import 'package:cached_network_image_platform_interface/cached_network_image_platform_interface.dart'
    show ImageRenderMethodForWeb;
import 'package:flutter/material.dart';
import '../services/author_image_service.dart';

/// Displays an author portrait from [directImageUrl] (ABS/BookOrbit) or, when
/// [useWikipediaFallback] is true and [directImageUrl] is null, resolves and
/// caches the portrait via [AuthorImageService].
class AuthorAvatarImage extends StatefulWidget {
  final String authorName;
  final String? directImageUrl;
  final Map<String, String>? httpHeaders;
  final bool useWikipediaFallback;
  final Widget placeholder;

  const AuthorAvatarImage({
    super.key,
    required this.authorName,
    required this.directImageUrl,
    required this.httpHeaders,
    required this.useWikipediaFallback,
    required this.placeholder,
  });

  @override
  State<AuthorAvatarImage> createState() => _AuthorAvatarImageState();
}

class _AuthorAvatarImageState extends State<AuthorAvatarImage> {
  Future<String?>? _wikiFuture;

  @override
  void initState() {
    super.initState();
    AuthorImageService.instance.revision.addListener(_onRevisionChanged);
    _initLookup();
  }

  @override
  void didUpdateWidget(covariant AuthorAvatarImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.authorName != widget.authorName ||
        oldWidget.directImageUrl != widget.directImageUrl ||
        oldWidget.useWikipediaFallback != widget.useWikipediaFallback) {
      setState(_initLookup);
    }
  }

  @override
  void dispose() {
    AuthorImageService.instance.revision.removeListener(_onRevisionChanged);
    super.dispose();
  }

  void _onRevisionChanged() {
    if (!mounted) return;
    if (widget.directImageUrl == null && widget.useWikipediaFallback) {
      setState(_initLookup);
    }
  }

  void _initLookup() {
    if (widget.directImageUrl == null && widget.useWikipediaFallback) {
      _wikiFuture = AuthorImageService.instance.getImageUrl(widget.authorName);
    } else {
      _wikiFuture = null;
    }
  }

  Widget _buildNetworkImage(String url, Map<String, String>? headers) {
    return CachedNetworkImage(
      imageRenderMethodForWeb: ImageRenderMethodForWeb.HttpGet,
      imageUrl: url,
      fit: BoxFit.cover,
      httpHeaders: headers,
      placeholder: (_, __) => widget.placeholder,
      errorWidget: (_, __, ___) => widget.placeholder,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.directImageUrl != null) {
      return _buildNetworkImage(widget.directImageUrl!, widget.httpHeaders);
    }
    if (_wikiFuture == null) {
      return widget.placeholder;
    }
    return FutureBuilder<String?>(
      future: _wikiFuture,
      builder: (context, snapshot) {
        final url = snapshot.data;
        if (url == null || url.isEmpty) {
          return widget.placeholder;
        }
        return _buildNetworkImage(url, null);
      },
    );
  }
}
