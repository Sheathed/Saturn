import 'package:flutter_test/flutter_test.dart';
import 'package:saturn/platform/deezer/deezer_api.dart';

void main() {
  group('DeezerAPI.parsePipeSearchResults', () {
    test('parses tracks, albums, artists, playlists, podcasts, episodes, radios and bestResult', () {
      final results = DeezerAPI.parsePipeSearchResults({
        'bestResult': {
          '__typename': 'InstantSearchTrackBestResult',
          'track': {
            'id': '999',
            'title': 'Best Track',
            'duration': 200,
            'isExplicit': true,
            'lyrics': {'id': '777'},
            'album': {
              'id': 'alb-best',
              'displayTitle': 'Best Album',
              'cover': {
                'small': [
                  'https://cdn-images.dzcdn.net/images/cover/abcdef123456/140x140-000000-80-0-0.jpg',
                ],
                'large': [
                  'https://cdn-images.dzcdn.net/images/cover/abcdef123456/1000x1000-000000-80-0-0.jpg',
                ],
              },
            },
            'contributors': {
              'edges': [
                {
                  'node': {'id': 'art-1', 'name': 'Artist One'},
                },
              ],
            },
          },
        },
        'results': {
          'tracks': {
            'edges': [
              {
                'node': {
                  'id': '999',
                  'title': 'Best Track',
                  'duration': 200,
                  'isExplicit': true,
                  'contributors': {'edges': []},
                },
              },
              {
                'node': {
                  'id': '70322130',
                  'title': 'Do I Wanna Know?',
                  'duration': 272,
                  'isExplicit': false,
                  'contributors': {
                    'edges': [
                      {
                        'node': {'id': '1182', 'name': 'Arctic Monkeys'},
                      },
                    ],
                  },
                },
              },
            ],
          },
          'albums': {
            'edges': [
              {
                'node': {
                  'id': '6899610',
                  'displayTitle': 'AM',
                  'isFavorite': true,
                  'releaseDate': '2013-08-01T00:00:00.000Z',
                  'hasIdentifiedAIContent': false,
                  'cover': {
                    'large': [
                      'https://cdn-images.dzcdn.net/images/cover/64e54e307bd5e2bdb27ffeb662fd910d/1000x1000-000000-80-0-0.jpg',
                    ],
                  },
                  'contributors': {
                    'edges': [
                      {
                        'node': {'id': '1182', 'name': 'Arctic Monkeys'},
                      },
                    ],
                  },
                },
              },
            ],
          },
          'artists': {
            'edges': [
              {
                'node': {
                  'id': '1182',
                  'name': 'Arctic Monkeys',
                  'fansCount': 123456,
                  'isFavorite': false,
                },
              },
            ],
          },
          'playlists': {
            'edges': [
              {
                'node': {
                  'id': 'pl-1',
                  'title': 'Indie Essentials',
                  'estimatedTracksCount': 50,
                  'fansCount': 1000,
                  'isFavorite': false,
                  'owner': {'id': 'u-1', 'name': 'Deezer'},
                },
              },
            ],
          },
          'podcasts': {
            'edges': [
              {
                'node': {
                  'id': 'pod-1',
                  'displayTitle': 'The Rest Is History',
                  'isFavorite': false,
                },
              },
            ],
          },
          'podcastEpisodes': {
            'edges': [
              {
                'node': {
                  'id': 'ep-1',
                  'title': 'Episode 1',
                  'description': 'Desc',
                  'duration': 3600,
                  'releaseDate': '2026-01-01T00:00:00.000Z',
                  'media': {'url': 'https://example.com/ep.mp3'},
                  'podcast': {
                    'id': 'pod-1',
                    'displayTitle': 'The Rest Is History',
                  },
                },
              },
            ],
          },
          'livestreams': {
            'edges': [
              {
                'node': {
                  'id': '11348',
                  'name': 'delta radio',
                  'cover': {
                    'large': [
                      'https://cdn-images.dzcdn.net/images/misc/271deb506ac885538439fc3478b56682/500x500-000000-80-0-0.jpg',
                    ],
                  },
                },
              },
            ],
          },
          'channels': {
            'edges': [
              {
                'node': {
                  'id': 'ch-1',
                  'name': 'Rock',
                  'slug': 'rock',
                  'backgroundColor': '#FF3366',
                  'picture': {
                    'large': [
                      'https://cdn-images.dzcdn.net/images/talk/9e00a55d2d107a5cf0e1927aa5238f4b/500x500-000000-80-0-0.jpg',
                    ],
                  },
                },
              },
            ],
          },
          'flowConfigs': {
            'edges': [
              {
                'node': {
                  'id': 'genre-rap',
                  'title': 'Rap',
                  'visuals': {
                    'dynamicPageIcon': {
                      'large': [
                        'https://cdn-images.dzcdn.net/images/misc/c2c807120ae250b0f77ed798788704e5/500x500-none-80-0-0.png',
                      ],
                    },
                  },
                },
              },
            ],
          },
        },
      });

      // bestResult track is prepended and deduplicated against results.tracks.
      expect(results.tracks?.length, 2);
      expect(results.tracks?.first.id, '999');
      expect(results.tracks?.first.albumArt?.imageHash, 'abcdef123456');
      expect(results.tracks?.first.lyrics?.id, '777');
      expect(results.tracks?[1].id, '70322130');

      expect(results.albums?.length, 1);
      expect(results.albums?.first.releaseDate, '2013-08-01');
      expect(results.albums?.first.hasIdentifiedAIContent, isFalse);

      expect(results.artists?.length, 1);
      expect(results.artists?.first.fans, 123456);

      expect(results.playlists?.length, 1);
      expect(results.playlists?.first.user?.name, 'Deezer');

      expect(results.shows?.length, 1);
      expect(results.shows?.first.name, 'The Rest Is History');

      expect(results.episodes?.length, 1);
      expect(results.episodes?.first.url, 'https://example.com/ep.mp3');
      expect(results.episodes?.first.publishedDate, '2026-01-01');

      expect(results.radios?.length, 1);
      expect(results.radios?.first.title, 'delta radio');
      expect(results.radios?.first.imageMd5, '271deb506ac885538439fc3478b56682');

      expect(results.platformSections?.length, 2);
      expect(results.platformSections?[0].title, 'Channels');
      expect(results.platformSections?[0].items.length, 1);
      final channel = results.platformSections?[0].items.first?.value;
      expect((channel as dynamic).backgroundImage?.type, 'talk');
      expect(results.platformSections?[1].title, 'Flow');
      expect(results.platformSections?[1].items.length, 1);
    });
  });
}
