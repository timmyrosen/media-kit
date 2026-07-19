import 'package:media_kit_video/src/picture_in_picture/picture_in_picture_ios.dart';

/// macOS 12+ implementation backed by `AVPictureInPictureController` and
/// `AVSampleBufferDisplayLayer` through the shared Darwin platform channels.
class PictureInPictureMacOS extends PictureInPictureIOS {}
