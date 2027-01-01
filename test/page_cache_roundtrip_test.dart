import 'dart:convert';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:saturn/api/definitions.dart';

String _encodeInIsolate(Object? value) => jsonEncode(value);

void main() {
  group('PageCache JSON round-trip encoding/decoding', () {
    test('HomePage round-trips every HomePageItemType across isolate boundary', () async {
      final show = Show(
        id: 'show-1',
        name: 'Test Podcast',
        creator: 'Host',
        description: 'Desc',
        art: ImageDetails(fullUrl: 'https://example.com/show.jpg'),
        platformId: 'deezer',
      );
      final track = Track(
        id: 'track-1',
        title: 'Test Track',
        album: Album(id: 'alb-1', title: 'Test Album', platformId: 'deezer'),
        artists: [Artist(id: 'art-1', name: 'Test Artist', platformId: 'deezer')],
        duration: const Duration(minutes: 3, seconds: 21),
        albumArt: ImageDetails(fullUrl: 'https://example.com/art.jpg'),
        addedDate: 1700000000,
        platformId: 'deezer',
      );
      final home = HomePage(
        sections: [
          HomePageSection(
            title: 'Mixed Section',
            layout: HomePageSectionLayout.ROW,
            items: [
              HomePageItem(type: HomePageItemType.TRACK, value: track),
              HomePageItem(
                type: HomePageItemType.ALBUM,
                value: Album(
                  id: 'alb-1',
                  title: 'Test Album',
                  artists: [Artist(id: 'art-1', name: 'Test Artist')],
                  platformId: 'deezer',
                ),
              ),
              HomePageItem(
                type: HomePageItemType.ARTIST,
                value: Artist(
                  id: 'art-1',
                  name: 'Test Artist',
                  highlight: ArtistHighlight(
                    type: ArtistHighlightType.ALBUM,
                    data: Album(id: 'alb-2', title: 'Highlight Album'),
                  ),
                ),
              ),
              HomePageItem(
                type: HomePageItemType.PLAYLIST,
                value: Playlist(
                  id: 'pl-1',
                  title: 'Test Playlist',
                  user: User(id: 'u-1', name: 'User'),
                  tracks: [track],
                ),
              ),
              HomePageItem(type: HomePageItemType.SHOW, value: show),
              HomePageItem(
                type: HomePageItemType.EPISODE,
                value: ShowEpisode(
                  id: 'ep-1',
                  title: 'Episode 1',
                  duration: const Duration(minutes: 45),
                  show: show,
                ),
              ),
              HomePageItem(
                type: HomePageItemType.RADIO,
                value: LiveRadio(
                  id: 'rad-1',
                  title: 'Radio 1',
                  platformId: 'deezer',
                ),
              ),
              HomePageItem(
                type: HomePageItemType.PLATFORM,
                platformId: 'deezer',
                platformType: 'smarttracklist',
                value: SmartTrackList(
                  id: 'stl-1',
                  title: 'Daily Mix',
                  tracks: [track],
                ),
              ),
              HomePageItem(
                type: HomePageItemType.PLATFORM,
                platformId: 'deezer',
                platformType: 'flow',
                value: DeezerFlow(
                  id: 'flow-1',
                  title: 'Flow',
                  target: 'flow',
                  cover: FlowImage(fullUrl: 'https://example.com/flow.jpg'),
                ),
              ),
              HomePageItem(
                type: HomePageItemType.PLATFORM,
                platformId: 'deezer',
                platformType: 'channel',
                value: DeezerChannel(
                  id: 'ch-1',
                  title: 'Pop',
                  target: 'channels/pop',
                  backgroundColor: const Color(0xFF112233),
                ),
              ),
            ],
          ),
        ],
      );

      final encoded = await compute(_encodeInIsolate, home.toJson());
      final decoded = HomePage.fromJson(
        jsonDecode(encoded) as Map<String, dynamic>,
      );

      expect(decoded.sections.length, 1);
      final items = decoded.sections.first.items;
      expect(items.length, 10);

      final decodedShow = items[4]?.value as Show;
      expect(decodedShow.id, 'show-1');
      expect(decodedShow.name, 'Test Podcast');
      expect(decodedShow.art?.fullUrl, 'https://example.com/show.jpg');

      final decodedChannel = items[9]?.value as DeezerChannel;
      expect(decodedChannel.backgroundColor?.toARGB32(), 0xFF112233);
    });
  });
}
