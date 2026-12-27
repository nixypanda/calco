module Component.ChatAttachments exposing
    ( Barcode
    , Entry
    , Limits
    , Model
    , Msg(..)
    , OutMsg(..)
    , PhotoProblem
    , Scanner
    , addMenu
    , canAddPhotos
    , cleared
    , closeEntry
    , init
    , isBarcode
    , isBusy
    , isEmpty
    , isReading
    , modalView
    , photoButton
    , reset
    , restore
    , thumbnail
    , trayView
    , update
    )

{-| The photos and barcode waiting to go with the next chat message.
-}

import Api.Client exposing (ApiError)
import Api.Foods exposing (BarcodeLookupResponse)
import Data.AssistantChat exposing (Photo, ShrunkPhotos)
import Data.BarcodeScan exposing (ScannerEvent)
import Element exposing (Element)
import Element.Background as Background
import Element.Border as Border
import Element.Font as Font
import Element.Region as Region
import Html
import Html.Attributes
import Html.Events
import I18n
import Json.Decode as Decode
import Translations.Ids exposing (TranslationId(..))
import Ui.Button as Button
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Icon as Icon
import Ui.Input as UiInput
import Ui.Typography as Typography
import View.BarcodeScanner as BarcodeScanner



-- MODEL


type alias Model =
    { photos : List Photo
    , barcode : Maybe Barcode
    , photoProblem : Maybe PhotoProblem
    , shrinking : Maybe Int
    , menuOpen : Bool
    , entry : Maybe Entry
    , nextId : Int
    }


{-| `name` stays empty until, or unless, CalCo knows the product.
-}
type alias Barcode =
    { code : String, name : Maybe String }


type PhotoProblem
    = TooManyPhotos
    | UnreadablePhoto


{-| The dialog that reads one barcode, by camera or by hand.
-}
type alias Entry =
    { text : String, invalid : Bool, scanner : Scanner }


type Scanner
    = NotScanning
    | Starting
    | Scanning
    | ScanFailed String


init : Model
init =
    { photos = []
    , barcode = Nothing
    , photoProblem = Nothing
    , shrinking = Nothing
    , menuOpen = False
    , entry = Nothing
    , nextId = 0
    }


{-| Ids keep counting, so photos still being shrunk can't land in a new chat.
-}
reset : Model -> Model
reset model =
    { init | nextId = model.nextId }


{-| After a send: what was attached now belongs to the message.
-}
cleared : Model -> Model
cleared model =
    { model | photos = [], barcode = Nothing, photoProblem = Nothing, menuOpen = False }


{-| Puts back what a message taken out of the chat carried.
-}
restore : { message | photos : List Photo, barcode : Maybe Barcode } -> Model -> Model
restore message model =
    { model
        | photos = message.photos ++ model.photos
        , barcode =
            case model.barcode of
                Just barcode ->
                    Just barcode

                Nothing ->
                    message.barcode
    }


isEmpty : Model -> Bool
isEmpty model =
    List.isEmpty model.photos && model.barcode == Nothing


isBusy : Model -> Bool
isBusy model =
    model.shrinking /= Nothing


isReading : Model -> Bool
isReading model =
    model.entry /= Nothing


closeEntry : Model -> Model
closeEntry model =
    { model | entry = Nothing }


maximumPerMessage : Int
maximumPerMessage =
    4


maximumPerChat : Int
maximumPerChat =
    8


remainingPhotos : Int -> Model -> Int
remainingPhotos sentPhotoCount model =
    min (maximumPerMessage - List.length model.photos)
        (maximumPerChat - sentPhotoCount - List.length model.photos)
        |> max 0


canAddPhotos : Int -> Model -> Bool
canAddPhotos sentPhotoCount model =
    model.shrinking == Nothing && remainingPhotos sentPhotoCount model > 0


{-| The lengths the server accepts, after spaces and dashes are dropped.
-}
isBarcode : String -> Bool
isBarcode code =
    String.length code >= 4 && String.length code <= 24 && String.all Char.isDigit code


digits : String -> String
digits =
    String.filter (\char -> char /= ' ' && char /= '-')



-- UPDATE


type Msg
    = MenuToggled
    | PhotosChosen { count : Int, files : Decode.Value }
    | PhotosShrunk ShrunkPhotos
    | PhotoRemoved Int
    | ScanClicked
    | TypeClicked
    | EntryChanged String
    | EntrySubmitted
    | EntryCancelled
    | ScannerEventReceived ScannerEvent
    | ProductFound String (Result ApiError BarcodeLookupResponse)
    | BarcodeRemoved


type OutMsg
    = NoOutMsg
    | ShrinkPhotos { ticket : Int, files : Decode.Value }
    | RevokePreviews (List String)
    | StartScanner
    | StopScanner
    | StopScannerAndLookUp String


{-| `sentPhotoCount` is how many photos the chat has already sent.
-}
update : { sentPhotoCount : Int } -> Msg -> Model -> ( Model, OutMsg )
update { sentPhotoCount } msg model =
    case msg of
        MenuToggled ->
            ( { model | menuOpen = not model.menuOpen }, NoOutMsg )

        PhotosChosen { count, files } ->
            if count == 0 || model.shrinking /= Nothing then
                ( model, NoOutMsg )

            else if count > remainingPhotos sentPhotoCount model then
                ( { model | photoProblem = Just TooManyPhotos, menuOpen = False }, NoOutMsg )

            else
                ( { model
                    | shrinking = Just model.nextId
                    , nextId = model.nextId + 1
                    , photoProblem = Nothing
                    , menuOpen = False
                  }
                , ShrinkPhotos { ticket = model.nextId, files = files }
                )

        PhotosShrunk { ticket, photos, unreadable } ->
            if model.shrinking == Just ticket then
                ( { model
                    | shrinking = Nothing
                    , nextId = model.nextId + List.length photos
                    , photos =
                        model.photos
                            ++ List.indexedMap
                                (\index photo ->
                                    { id = model.nextId + index
                                    , file = photo.file
                                    , url = photo.url
                                    }
                                )
                                photos
                    , photoProblem =
                        if unreadable > 0 then
                            Just UnreadablePhoto

                        else
                            Nothing
                  }
                , NoOutMsg
                )

            else
                ( model, RevokePreviews (List.map .url photos) )

        PhotoRemoved id ->
            ( { model
                | photos = List.filter (\photo -> photo.id /= id) model.photos
                , photoProblem = Nothing
              }
            , NoOutMsg
            )

        ScanClicked ->
            ( { model
                | menuOpen = False
                , entry = Just { text = "", invalid = False, scanner = Starting }
              }
            , StartScanner
            )

        TypeClicked ->
            ( { model
                | menuOpen = False
                , entry = Just { text = "", invalid = False, scanner = NotScanning }
              }
            , NoOutMsg
            )

        EntryChanged text ->
            ( mapEntry (\entry -> { entry | text = text, invalid = False }) model, NoOutMsg )

        EntrySubmitted ->
            case model.entry of
                Just entry ->
                    if isBarcode (digits entry.text) then
                        capture (digits entry.text) model

                    else
                        ( { model | entry = Just { entry | invalid = True } }, NoOutMsg )

                Nothing ->
                    ( model, NoOutMsg )

        EntryCancelled ->
            ( closeEntry model, StopScanner )

        ScannerEventReceived event ->
            applyScannerEvent event model

        ProductFound code result ->
            -- The number is enough to ask with, so a failed lookup is not an error here.
            ( { model
                | barcode =
                    Maybe.map
                        (\barcode ->
                            if barcode.code == code then
                                { barcode
                                    | name =
                                        Result.map (.product >> .name) result
                                            |> Result.toMaybe
                                }

                            else
                                barcode
                        )
                        model.barcode
              }
            , NoOutMsg
            )

        BarcodeRemoved ->
            ( { model | barcode = Nothing }, NoOutMsg )


capture : String -> Model -> ( Model, OutMsg )
capture code model =
    ( { model | entry = Nothing, barcode = Just { code = code, name = Nothing } }
    , StopScannerAndLookUp code
    )


applyScannerEvent : ScannerEvent -> Model -> ( Model, OutMsg )
applyScannerEvent event model =
    let
        withScanner : Scanner -> ( Model, OutMsg )
        withScanner scanner =
            ( mapEntry (\entry -> { entry | scanner = scanner }) model, NoOutMsg )
    in
    if model.entry == Nothing then
        ( model, NoOutMsg )

    else
        case event.event of
            "started" ->
                withScanner Scanning

            "stopped" ->
                withScanner NotScanning

            "failed" ->
                withScanner
                    (ScanFailed
                        (Maybe.withDefault (I18n.en TidFoodSearchErrorScannerStart) event.message)
                    )

            "detected" ->
                case Maybe.map digits event.barcode of
                    Just code ->
                        if isBarcode code then
                            capture code model

                        else
                            ( model, NoOutMsg )

                    Nothing ->
                        ( model, NoOutMsg )

            _ ->
                ( model, NoOutMsg )


mapEntry : (Entry -> Entry) -> Model -> Model
mapEntry change model =
    { model | entry = Maybe.map change model.entry }



-- VIEW


{-| What `addMenu` and `photoButton` need to know about the chat around them.
-}
type alias Limits =
    { supportsImages : Bool, sentPhotoCount : Int, enabled : Bool }


{-| The plus button and, once open, its choices above the message field.
-}
addMenu : Env -> Limits -> Model -> { button : Element Msg, choices : Element Msg }
addMenu env limits model =
    { button =
        Button.iconButtonWithAttributes env.device
            env.theme
            [ UiCommon.testId "chat-add"
            , Element.htmlAttribute
                (Html.Attributes.attribute "aria-expanded"
                    (if model.menuOpen then
                        "true"

                     else
                        "false"
                    )
                )
            ]
            { icon =
                if model.menuOpen then
                    Icon.Close

                else
                    Icon.Plus
            , title = I18n.t env.language TidChatAdd
            , onPress =
                if limits.enabled then
                    Just MenuToggled

                else
                    Nothing
            , tone = Button.Ghost
            }
    , choices =
        if model.menuOpen && limits.enabled then
            Element.wrappedRow
                [ Element.width Element.fill
                , Element.spacing DesignTokens.space8
                , UiCommon.testId "chat-add-menu"
                ]
                [ photoButton env limits model
                , choice env TidChatScanBarcode ScanClicked
                , choice env TidChatTypeBarcode TypeClicked
                ]

        else
            Element.none
    }


choice : Env -> TranslationId -> Msg -> Element Msg
choice env label onPress =
    Button.textButton env.device
        env.theme
        { tone = Button.Ghost
        , width = Button.ContentWidth
        , label = I18n.t env.language label
        , onPress = onPress
        , submitState = Nothing
        , submittingLabel = Nothing
        , trailing = Nothing
        }


{-| A file input drawn as a button. Phones offer the camera from it too.
-}
photoButton : Env -> Limits -> Model -> Element Msg
photoButton env limits model =
    let
        disabled : Bool
        disabled =
            not (limits.enabled && canAddPhotos limits.sentPhotoCount model)
    in
    if limits.supportsImages then
        Element.html <|
            Html.label
                [ Html.Attributes.classList
                    [ ( "photo-capture-label", True )
                    , ( "photo-capture-label--disabled", disabled )
                    ]
                ]
                [ Html.span [] [ Html.text (I18n.t env.language TidAssistantChoosePhotos) ]
                , Html.input
                    [ Html.Attributes.type_ "file"
                    , Html.Attributes.accept "image/*"
                    , Html.Attributes.multiple True
                    , Html.Attributes.disabled disabled
                    , Html.Attributes.attribute "aria-label"
                        (I18n.t env.language TidAssistantChoosePhotos)
                    , Html.Attributes.attribute "data-testid" "chat-photo-input"
                    , Html.Attributes.value ""
                    , Html.Events.on "change" chosenDecoder
                    ]
                    []
                ]

    else
        Element.none


chosenDecoder : Decode.Decoder Msg
chosenDecoder =
    Decode.map2 (\count files -> PhotosChosen { count = count, files = files })
        (Decode.at [ "target", "files", "length" ] Decode.int)
        (Decode.at [ "target", "files" ] Decode.value)


{-| What is attached, above the message field.
-}
trayView : Env -> { enabled : Bool } -> Model -> List (Element Msg)
trayView env { enabled } model =
    let
        problems : List (Element Msg)
        problems =
            case model.photoProblem of
                Just problem ->
                    [ Feedback.errorBanner env.theme
                        (I18n.t env.language
                            (case problem of
                                TooManyPhotos ->
                                    TidChatPhotoLimit

                                UnreadablePhoto ->
                                    TidChatPhotoUnreadable
                            )
                        )
                    ]

                Nothing ->
                    []

        progress : List (Element Msg)
        progress =
            if isBusy model then
                [ Element.el [ Region.announce ]
                    (Typography.mutedCaption env.theme
                        (I18n.t env.language TidChatPreparingPhotos)
                    )
                ]

            else
                []

        photos : List (Element Msg)
        photos =
            if List.isEmpty model.photos then
                []

            else
                [ Element.wrappedRow
                    [ Element.spacing DesignTokens.space12, UiCommon.testId "chat-photos" ]
                    (List.map (attachedPhoto env enabled) model.photos)
                ]
    in
    problems
        ++ progress
        ++ photos
        ++ (case model.barcode of
                Just barcode ->
                    [ attachedBarcode env enabled barcode ]

                Nothing ->
                    []
           )


attachedPhoto : Env -> Bool -> Photo -> Element Msg
attachedPhoto env enabled photo =
    Element.row [ Element.spacing DesignTokens.space4 ]
        [ thumbnail (I18n.t env.language TidChatPhoto) photo
        , removeButton env enabled TidAssistantRemovePhoto (PhotoRemoved photo.id)
        ]


thumbnail : String -> Photo -> Element msg
thumbnail description photo =
    Element.image
        [ Element.width (Element.px 64)
        , Element.height (Element.px 64)
        , Border.rounded DesignTokens.radiusControl
        , Element.clip
        , UiCommon.uiClass "ui-chat-photo"
        ]
        { src = photo.url, description = description }


attachedBarcode : Env -> Bool -> Barcode -> Element Msg
attachedBarcode env enabled barcode =
    Element.row
        [ Element.width Element.fill
        , Element.spacing DesignTokens.space8
        , Element.paddingXY DesignTokens.space12 DesignTokens.space4
        , Background.color env.theme.card
        , Border.width 1
        , Border.color env.theme.divider
        , Border.rounded DesignTokens.radiusControl
        , UiCommon.testId "chat-barcode"
        ]
        [ Element.column
            [ Element.width Element.fill
            , UiCommon.minWidthZero
            , Element.spacing DesignTokens.space4
            ]
            (case barcode.name of
                Just name ->
                    [ Element.paragraph [ Font.semiBold ] [ Element.text name ]
                    , Typography.mutedCaption env.theme barcode.code
                    ]

                Nothing ->
                    [ Element.text (I18n.t env.language TidChatBarcode ++ " " ++ barcode.code) ]
            )
        , removeButton env enabled TidChatRemoveBarcode BarcodeRemoved
        ]


removeButton : Env -> Bool -> TranslationId -> Msg -> Element Msg
removeButton env enabled title onPress =
    Button.iconButton env.device
        env.theme
        { icon = Icon.Close
        , title = I18n.t env.language title
        , onPress =
            if enabled then
                Just onPress

            else
                Nothing
        , tone = Button.Ghost
        }


modalView : Env -> Model -> Maybe (Element Msg)
modalView env model =
    Maybe.map (entryView env) model.entry


entryView : Env -> Entry -> Element Msg
entryView env entry =
    let
        camera : List (Element Msg)
        camera =
            case entry.scanner of
                NotScanning ->
                    []

                Starting ->
                    [ BarcodeScanner.preview env.theme
                        (I18n.t env.language TidFoodSearchStartingCamera)
                    ]

                Scanning ->
                    [ BarcodeScanner.preview env.theme
                        (I18n.t env.language TidFoodSearchCenterBarcode)
                    ]

                ScanFailed message ->
                    [ Feedback.errorBanner env.theme message ]
    in
    Feedback.modalOverlay env.theme
        { title = I18n.t env.language TidChatBarcode
        , body =
            camera
                ++ [ UiInput.searchInput env.theme
                        { onChange = EntryChanged
                        , text = entry.text
                        , label =
                            UiInput.LabelInside
                                (I18n.t env.language TidFoodSearchEnterBarcode)
                        , extraAttrs = [ submitOnEnter, UiInput.numericInputMode ]
                        }
                   , if entry.invalid then
                        Feedback.errorBanner env.theme
                            (I18n.t env.language TidChatErrorInvalidBarcode)

                     else
                        Element.none
                   ]
        , actions =
            Button.bottomActionButtons env.device
                env.theme
                [ { label = I18n.t env.language TidCommonCancel
                  , onPress = EntryCancelled
                  , tone = Button.Ghost
                  }
                , { label = I18n.t env.language TidChatUseBarcode
                  , onPress = EntrySubmitted
                  , tone = Button.Primary
                  }
                ]
        , onBackgroundPress = Just EntryCancelled
        }


submitOnEnter : Element.Attribute Msg
submitOnEnter =
    Decode.field "key" Decode.string
        |> Decode.andThen
            (\key ->
                if key == "Enter" then
                    Decode.succeed ( EntrySubmitted, True )

                else
                    Decode.fail "not handled"
            )
        |> Html.Events.preventDefaultOn "keydown"
        |> Element.htmlAttribute
