module Component.ChatRowEditor exposing
    ( Model
    , Msg(..)
    , NutrientField
    , OpenMenu
    , OutMsg(..)
    , Problem
    , ServingField
    , Subject
    , initFood
    , initLog
    , update
    , view
    )

{-| Edits one row of the AI chat's card in place. Nothing is sent to the server
here.
-}

import Api.Foods exposing (NutrientItem)
import Component.ChatAttachments as Attachments
import Data.AssistantChat as AssistantChat
    exposing
        ( CardFood
        , CardItem(..)
        , CardLog
        , DraftServing
        , FoodDraft
        )
import Data.MealSlot as MealSlot exposing (MealSlot)
import Data.Nutrition exposing (NutrientAmount)
import Element exposing (Element)
import I18n
import Lib.Date as LocalDate
import Lib.ListExtra as ListExtra
import Lib.Number as Number
import Lib.Text as Text
import Translations.Ids exposing (TranslationId(..))
import Translations.Util exposing (Language)
import Ui.Button as Button
import Ui.Common as UiCommon
import Ui.DesignTokens as DesignTokens
import Ui.Env exposing (Env)
import Ui.Feedback as Feedback
import Ui.Icon as Icon
import Ui.Input as UiInput
import Ui.Surface as Surface
import Ui.Typography as Typography
import View.Nutrients



-- MODEL


type alias Model =
    { subject : Subject
    , name : String
    , brand : String
    , nutrients : List NutrientField
    , servings : List ServingField
    , categories : String
    , defaultQuantity : String
    , defaultUnit : String
    , barcode : String
    , amount : String
    , scaledAmount : Maybe Float
    , date : String
    , mealSlot : Maybe MealSlot
    , openMenu : OpenMenu
    , error : Maybe Problem
    }


type Subject
    = FoodSubject CardFood
    | LogSubject CardLog


{-| `value` is the exact number behind the rounded `text`, so repeated changes of
the amount don't drift.
-}
type alias NutrientField =
    { code : String, unit : String, value : Maybe Float, text : String }


type alias ServingField =
    { id : Int, unit : String, grams : String }


type OpenMenu
    = NoMenu
    | MealMenu
    | PortionUnitMenu
    | NutrientMenu


type Problem
    = NameMissing
    | AmountInvalid
    | DateInvalid
    | NutrientInvalid String
    | ServingInvalid String
    | ServingUnitMissing
    | ServingRepeated String
    | PortionInvalid
    | BarcodeInvalid
    | TooMuchText


initFood : CardFood -> Model
initFood food =
    let
        known : List String
        known =
            List.map .code food.draft.nutrients

        missing : List NutrientField
        missing =
            requiredCodes
                |> List.filter (\code -> not (List.member code known))
                |> List.map (\code -> nutrientField code (AssistantChat.nutrientUnit code) Nothing)
    in
    { subject = FoodSubject food
    , name = food.draft.name
    , brand = Maybe.withDefault "" food.draft.brand
    , nutrients =
        List.map
            (\nutrient ->
                nutrientField nutrient.code
                    (AssistantChat.nutrientUnit nutrient.code)
                    (AssistantChat.parseAmount nutrient.amountPer100g)
            )
            food.draft.nutrients
            ++ missing
    , servings =
        List.indexedMap
            (\index serving ->
                { id = index, unit = serving.unit, grams = serving.gramsPerUnit }
            )
            food.draft.servings
    , categories = String.join ", " food.draft.categories
    , defaultQuantity = Maybe.withDefault "" food.draft.defaultQuantity
    , defaultUnit = Maybe.withDefault gramUnit food.draft.defaultUnit
    , barcode = Maybe.withDefault "" food.draft.barcode
    , amount = ""
    , scaledAmount = Nothing
    , date = ""
    , mealSlot = Nothing
    , openMenu = NoMenu
    , error = Nothing
    }


initLog : CardLog -> Model
initLog log =
    { subject = LogSubject log
    , name = log.name
    , brand = Maybe.withDefault "" log.brand
    , nutrients =
        List.map
            (\nutrient ->
                nutrientField nutrient.code
                    nutrient.unit
                    (AssistantChat.parseAmount nutrient.amount)
            )
            log.nutrients
    , servings = []
    , categories = ""
    , defaultQuantity = ""
    , defaultUnit = gramUnit
    , barcode = ""
    , amount = log.quantity.amount
    , scaledAmount = positiveAmount log.quantity.amount
    , date = LocalDate.format log.logDate
    , mealSlot = log.mealSlot
    , openMenu = NoMenu
    , error = Nothing
    }


nutrientField : String -> String -> Maybe Float -> NutrientField
nutrientField code unit value =
    { code = code
    , unit = unit
    , value = value
    , text = Maybe.map (Number.toFixedTrimmed 2) value |> Maybe.withDefault ""
    }


gramUnit : String
gramUnit =
    "g"


requiredCodes : List String
requiredCodes =
    [ "ENERGY_KCAL", "PROTEIN_G", "CARBS_G", "FAT_G" ]


positiveAmount : String -> Maybe Float
positiveAmount raw =
    AssistantChat.parseAmount raw
        |> Maybe.andThen
            (\value ->
                if value > 0 then
                    Just value

                else
                    Nothing
            )


{-| Only a one-off log stores its own name and nutrients; the others take them
from the food.
-}
canEditValues : Model -> Bool
canEditValues model =
    case model.subject of
        FoodSubject _ ->
            True

        LogSubject log ->
            log.item == OneOffItem



-- UPDATE


type Msg
    = NameChanged String
    | BrandChanged String
    | AmountChanged String
    | NutrientChanged String String
    | NutrientAdded String
    | ServingAdded
    | ServingUnitChanged Int String
    | ServingGramsChanged Int String
    | ServingRemoved Int
    | CategoriesChanged String
    | DefaultQuantityChanged String
    | DefaultUnitChanged String
    | BarcodeChanged String
    | DateChanged String
    | MenuToggled OpenMenu
    | MealSlotChanged (Maybe MealSlot)
    | DoneClicked
    | CancelClicked
    | RemoveClicked


type OutMsg
    = NoOutMsg
    | FoodEdited CardFood
    | LogEdited CardLog
    | RemoveRequested
    | Cancelled


update : Msg -> Model -> ( Model, OutMsg )
update msg shown =
    let
        model : Model
        model =
            { shown | error = Nothing }
    in
    case msg of
        NameChanged name ->
            ( { model | name = name }, NoOutMsg )

        BrandChanged brand ->
            ( { model | brand = brand }, NoOutMsg )

        AmountChanged amount ->
            ( scaleNutrients { model | amount = amount }, NoOutMsg )

        NutrientChanged code text ->
            ( { model
                | nutrients =
                    updateWhen (\field -> field.code == code)
                        (\field ->
                            { field | text = text, value = AssistantChat.parseAmount text }
                        )
                        model.nutrients
              }
            , NoOutMsg
            )

        NutrientAdded code ->
            ( { model
                | openMenu = NoMenu
                , nutrients =
                    if List.any (\field -> field.code == code) model.nutrients then
                        model.nutrients

                    else
                        model.nutrients
                            ++ [ nutrientField code (AssistantChat.nutrientUnit code) Nothing ]
              }
            , NoOutMsg
            )

        ServingAdded ->
            ( { model
                | servings =
                    model.servings
                        ++ [ { id =
                                List.map .id model.servings
                                    |> List.maximum
                                    |> Maybe.map ((+) 1)
                                    |> Maybe.withDefault 0
                             , unit = ""
                             , grams = ""
                             }
                           ]
              }
            , NoOutMsg
            )

        ServingUnitChanged id unit ->
            ( { model
                | servings =
                    updateWhen (\field -> field.id == id)
                        (\field -> { field | unit = unit })
                        model.servings
                , defaultUnit =
                    if List.member { id = id, unit = model.defaultUnit } (unitsById model) then
                        unit

                    else
                        model.defaultUnit
              }
            , NoOutMsg
            )

        ServingGramsChanged id grams ->
            ( { model
                | servings =
                    updateWhen (\field -> field.id == id)
                        (\field -> { field | grams = grams })
                        model.servings
              }
            , NoOutMsg
            )

        ServingRemoved id ->
            let
                kept : Model
                kept =
                    { model | servings = List.filter (\field -> field.id /= id) model.servings }
            in
            ( if List.member kept.defaultUnit (portionUnits kept) then
                kept

              else
                { kept | defaultUnit = gramUnit, defaultQuantity = "" }
            , NoOutMsg
            )

        CategoriesChanged text ->
            ( { model | categories = text }, NoOutMsg )

        DefaultQuantityChanged text ->
            ( { model | defaultQuantity = text }, NoOutMsg )

        DefaultUnitChanged unit ->
            ( { model | defaultUnit = unit, openMenu = NoMenu }, NoOutMsg )

        BarcodeChanged text ->
            ( { model | barcode = text }, NoOutMsg )

        DateChanged date ->
            ( { model | date = date }, NoOutMsg )

        MenuToggled menu ->
            ( { model
                | openMenu =
                    if model.openMenu == menu then
                        NoMenu

                    else
                        menu
              }
            , NoOutMsg
            )

        MealSlotChanged slot ->
            ( { model | mealSlot = slot, openMenu = NoMenu }, NoOutMsg )

        DoneClicked ->
            case edited model of
                Ok outMsg ->
                    ( model, outMsg )

                Err problem ->
                    ( { model | error = Just problem }, NoOutMsg )

        CancelClicked ->
            ( model, Cancelled )

        RemoveClicked ->
            ( model, RemoveRequested )


unitsById : Model -> List { id : Int, unit : String }
unitsById model =
    List.map (\field -> { id = field.id, unit = field.unit }) model.servings


{-| What the default portion can be measured in.
-}
portionUnits : Model -> List String
portionUnits model =
    (gramUnit :: List.map (.unit >> String.trim) model.servings)
        |> List.filter (not << String.isEmpty)
        |> ListExtra.uniqueBy identity


updateWhen : (a -> Bool) -> (a -> a) -> List a -> List a
updateWhen matches change =
    List.map
        (\item ->
            if matches item then
                change item

            else
                item
        )


scaleNutrients : Model -> Model
scaleNutrients model =
    case ( positiveAmount model.amount, model.scaledAmount ) of
        ( Just amount, Just previous ) ->
            { model
                | scaledAmount = Just amount
                , nutrients =
                    List.map
                        (\field ->
                            nutrientField field.code
                                field.unit
                                (Maybe.map (\value -> value * amount / previous) field.value)
                        )
                        model.nutrients
            }

        _ ->
            model


edited : Model -> Result Problem OutMsg
edited model =
    case ( Text.blankToMaybe model.name, firstNutrientProblem model ) of
        ( Nothing, _ ) ->
            Err NameMissing

        ( _, Just problem ) ->
            Err problem

        ( Just name, Nothing ) ->
            if isTooLong name model then
                Err TooMuchText

            else
                editedSubject name model


editedSubject : String -> Model -> Result Problem OutMsg
editedSubject name model =
    case model.subject of
        FoodSubject food ->
            editedFood name food model

        LogSubject log ->
            editedLog name log model


{-| The chat API refuses a card over these limits, so one long row would fail every
later message.
-}
isTooLong : String -> Model -> Bool
isTooLong name model =
    let
        categories : List String
        categories =
            parsedCategories model.categories
    in
    List.any (\text -> String.length text > 500) [ name, model.brand ]
        || (List.length categories > 50)
        || List.any (\category -> String.length category > 200) categories
        || (List.length model.servings > 50)
        || List.any (\serving -> String.length serving.unit > 100) model.servings


firstNutrientProblem : Model -> Maybe Problem
firstNutrientProblem model =
    let
        required : String -> Bool
        required code =
            case model.subject of
                FoodSubject _ ->
                    List.member code requiredCodes

                LogSubject _ ->
                    False
    in
    model.nutrients
        |> List.filter
            (\field ->
                field.value == Nothing && (required field.code || not (Text.isBlank field.text))
            )
        |> List.head
        |> Maybe.map (NutrientInvalid << .code)


editedFood : String -> CardFood -> Model -> Result Problem OutMsg
editedFood name food model =
    Result.map3
        (\servings portion barcode ->
            let
                draft : FoodDraft
                draft =
                    { name = name
                    , brand = Text.blankToMaybe model.brand
                    , categories = parsedCategories model.categories
                    , defaultQuantity = portion
                    , defaultUnit = Maybe.map (\_ -> String.trim model.defaultUnit) portion
                    , barcode = barcode
                    , nutrients =
                        amounts model.nutrients
                            |> List.map
                                (\nutrient ->
                                    { code = nutrient.code, amountPer100g = nutrient.amount }
                                )
                    , servings = servings
                    }
            in
            FoodEdited
                { food
                    | draft = draft
                    , changedCodes =
                        food.changedCodes
                            ++ changedNutrients food.draft model
                            |> ListExtra.uniqueBy identity
                }
        )
        (editedServings model.servings)
        (editedPortion model.defaultQuantity)
        (editedBarcode model.barcode)


{-| A value the user typed no longer comes from the food's source.
-}
changedNutrients : FoodDraft -> Model -> List String
changedNutrients before model =
    let
        known : String -> Maybe Float
        known code =
            before.nutrients
                |> List.filter (\nutrient -> nutrient.code == code)
                |> List.head
                |> Maybe.andThen (.amountPer100g >> AssistantChat.parseAmount)
    in
    model.nutrients
        |> List.filter (\field -> field.value /= known field.code)
        |> List.map .code


parsedCategories : String -> List String
parsedCategories text =
    text
        |> String.split ","
        |> List.filterMap Text.blankToMaybe
        |> List.map String.toLower
        |> ListExtra.uniqueBy identity


editedServings : List ServingField -> Result Problem (List DraftServing)
editedServings fields =
    let
        units : List String
        units =
            gramUnit :: List.map (.unit >> String.trim) fields

        serving : ServingField -> Result Problem DraftServing
        serving field =
            let
                unit : String
                unit =
                    String.trim field.unit
            in
            if String.isEmpty unit then
                Err ServingUnitMissing

            else if List.length (List.filter ((==) unit) units) > 1 then
                Err (ServingRepeated unit)

            else
                positiveAmount field.grams
                    |> Maybe.andThen (atMost 100000)
                    |> Result.fromMaybe (ServingInvalid unit)
                    |> Result.map
                        (\_ -> { unit = unit, gramsPerUnit = canonicalAmount field.grams })
    in
    fields |> List.map serving |> ListExtra.combineErrors


atMost : Float -> Float -> Maybe Float
atMost maximum value =
    if value <= maximum then
        Just value

    else
        Nothing


editedPortion : String -> Result Problem (Maybe String)
editedPortion text =
    if Text.isBlank text then
        Ok Nothing

    else
        positiveAmount text
            |> Result.fromMaybe PortionInvalid
            |> Result.map (\_ -> Just (canonicalAmount text))


editedBarcode : String -> Result Problem (Maybe String)
editedBarcode text =
    let
        code : String
        code =
            String.filter (\char -> char /= ' ' && char /= '-') text
    in
    if String.isEmpty code then
        Ok Nothing

    else if Attachments.isBarcode code then
        Ok (Just code)

    else
        Err BarcodeInvalid


editedLog : String -> CardLog -> Model -> Result Problem OutMsg
editedLog name log model =
    case ( positiveAmount model.amount, LocalDate.fromString (String.trim model.date) ) of
        ( Nothing, _ ) ->
            Err AmountInvalid

        ( _, Nothing ) ->
            Err DateInvalid

        ( Just _, Just date ) ->
            let
                moved : CardLog
                moved =
                    { log
                        | logDate = date
                        , mealSlot = model.mealSlot
                        , quantity =
                            { amount = canonicalAmount model.amount, unit = log.quantity.unit }
                        , nutrients = amounts model.nutrients
                    }
            in
            Ok
                (LogEdited
                    (if canEditValues model then
                        { moved | name = name, brand = Text.blankToMaybe model.brand }

                     else
                        moved
                    )
                )


canonicalAmount : String -> String
canonicalAmount =
    String.trim >> Number.normalizeDecimalSeparator


amounts : List NutrientField -> List NutrientAmount
amounts fields =
    List.filterMap
        (\field ->
            Maybe.map
                (\value ->
                    { code = field.code
                    , amount = AssistantChat.amountText value
                    , unit = field.unit
                    }
                )
                field.value
        )
        fields



-- VIEW


{-| `catalog` is every nutrient CalCo stores, for adding one the food lacks.
-}
view : Env -> List NutrientItem -> Model -> Element Msg
view env catalog model =
    let
        ( title, body ) =
            case model.subject of
                FoodSubject _ ->
                    ( TidChatEditFood
                    , identityFields env model
                        ++ detailFields env model
                        ++ servingFields env model
                        ++ nutrientFields env TidChatPer100g model
                        ++ addNutrientField env catalog model
                    )

                LogSubject log ->
                    ( TidChatEditEntry
                    , (if canEditValues model then
                        identityFields env model

                       else
                        [ Typography.subsectionTitle env.theme log.name ]
                      )
                        ++ portionFields env log model
                        ++ nutrientFields env TidChatTotal model
                        ++ (if canEditValues model then
                                addNutrientField env catalog model

                            else
                                []
                           )
                    )
    in
    Element.el [ Element.width Element.fill, UiCommon.testId "chat-row-editor" ]
        (Surface.section env.theme
            { header = Just (Typography.sectionTitle env.theme (I18n.t env.language title))
            , body = errorView env model ++ body
            , footer = Just (actionsView env)
            }
        )


errorView : Env -> Model -> List (Element Msg)
errorView env model =
    case model.error of
        Just problem ->
            [ Feedback.errorBanner env.theme (problemMessage env.language problem) ]

        Nothing ->
            []


problemMessage : Language -> Problem -> String
problemMessage language problem =
    case problem of
        NameMissing ->
            I18n.t language TidFoodEditorErrorNameRequired

        AmountInvalid ->
            I18n.t language
                (TidFoodEditorErrorNumberGreaterThanZero (I18n.t language TidNutrientTableAmount))

        DateInvalid ->
            I18n.t language TidFoodEditorErrorInvalidDate

        NutrientInvalid code ->
            I18n.t language
                (TidChatErrorInvalidAmount (View.Nutrients.nutrientLabel language code))

        ServingInvalid unit ->
            I18n.t language (TidFoodEditorErrorNumberGreaterThanZero unit)

        ServingUnitMissing ->
            I18n.t language TidChatErrorServingName

        ServingRepeated unit ->
            I18n.t language (TidCustomFoodDuplicateServingUnit unit)

        PortionInvalid ->
            I18n.t language
                (TidFoodEditorErrorNumberGreaterThanZero
                    (I18n.t language TidFoodEditorDefaultPortion)
                )

        BarcodeInvalid ->
            I18n.t language TidChatErrorInvalidBarcode

        TooMuchText ->
            I18n.t language TidChatErrorTooMuchText


identityFields : Env -> Model -> List (Element Msg)
identityFields env model =
    [ UiInput.input env.theme
        { label = I18n.t env.language TidFoodEditorName
        , value = model.name
        , onChange = NameChanged
        }
    , UiInput.input env.theme
        { label = I18n.t env.language TidFoodEditorBrand
        , value = model.brand
        , onChange = BrandChanged
        }
    ]


portionFields : Env -> CardLog -> Model -> List (Element Msg)
portionFields env log model =
    [ UiInput.numericInput env.theme
        { label = labelWithUnit (I18n.t env.language TidNutrientTableAmount) log.quantity.unit
        , value = model.amount
        , onChange = AmountChanged
        }
    , UiInput.selectDropdown env.device
        env.theme
        env.language
        { label = I18n.t env.language TidTitleMeal
        , selected = model.mealSlot
        , options =
            ( Nothing, I18n.t env.language TidFoodEditorMealNone )
                :: List.map
                    (\slot -> ( Just slot, MealSlot.label env.language slot ))
                    MealSlot.all
        , onChange = MealSlotChanged
        , isOpen = model.openMenu == MealMenu
        , onToggle = MenuToggled MealMenu
        }
    , UiInput.input env.theme
        { label = I18n.t env.language TidFoodEditorDateLabel
        , value = model.date
        , onChange = DateChanged
        }
    ]


detailFields : Env -> Model -> List (Element Msg)
detailFields env model =
    [ UiInput.input env.theme
        { label = I18n.t env.language TidFoodEditorCategories
        , value = model.categories
        , onChange = CategoriesChanged
        }
    , UiInput.numericInput env.theme
        { label = I18n.t env.language TidChatBarcode
        , value = model.barcode
        , onChange = BarcodeChanged
        }
    ]


servingFields : Env -> Model -> List (Element Msg)
servingFields env model =
    Typography.subsectionTitle env.theme (I18n.t env.language TidFoodEditorServings)
        :: List.map (servingField env) model.servings
        ++ [ button env Button.Ghost TidFoodEditorAddServing ServingAdded
           , fieldGrid
                [ UiInput.numericInput env.theme
                    { label = I18n.t env.language TidFoodEditorDefaultPortion
                    , value = model.defaultQuantity
                    , onChange = DefaultQuantityChanged
                    }
                , UiInput.selectDropdown env.device
                    env.theme
                    env.language
                    { label = I18n.t env.language TidChatPortionUnit
                    , selected = model.defaultUnit
                    , options = List.map (\unit -> ( unit, unit )) (portionUnits model)
                    , onChange = DefaultUnitChanged
                    , isOpen = model.openMenu == PortionUnitMenu
                    , onToggle = MenuToggled PortionUnitMenu
                    }
                ]
           ]


servingField : Env -> ServingField -> Element Msg
servingField env field =
    Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
        [ Element.el [ Element.width Element.fill ]
            (UiInput.input env.theme
                { label = I18n.t env.language TidChatServingName
                , value = field.unit
                , onChange = ServingUnitChanged field.id
                }
            )
        , Element.el [ Element.width Element.fill ]
            (UiInput.numericInput env.theme
                { label = I18n.t env.language TidChatServingGrams
                , value = field.grams
                , onChange = ServingGramsChanged field.id
                }
            )
        , Element.el [ Element.alignBottom ]
            (Button.iconButton env.device
                env.theme
                { icon = Icon.Close
                , title = I18n.t env.language (TidChatRemoveServing field.unit)
                , onPress = Just (ServingRemoved field.id)
                , tone = Button.Ghost
                }
            )
        ]


addNutrientField : Env -> List NutrientItem -> Model -> List (Element Msg)
addNutrientField env catalog model =
    let
        shown : List String
        shown =
            List.map .code model.nutrients

        missing : List ( String, String )
        missing =
            catalog
                |> List.filter (\item -> not (List.member item.code shown))
                |> List.map
                    (\item ->
                        ( item.code, View.Nutrients.nutrientLabel env.language item.code )
                    )

        label : String
        label =
            I18n.t env.language TidFoodEditorAddNutrient
    in
    if List.isEmpty missing then
        []

    else
        [ UiInput.selectDropdown env.device
            env.theme
            env.language
            { label = label
            , selected = ""
            , options = ( "", "—" ) :: missing
            , onChange =
                \code ->
                    if String.isEmpty code then
                        MenuToggled NutrientMenu

                    else
                        NutrientAdded code
            , isOpen = model.openMenu == NutrientMenu
            , onToggle = MenuToggled NutrientMenu
            }
        ]


nutrientFields : Env -> TranslationId -> Model -> List (Element Msg)
nutrientFields env title model =
    [ Typography.subsectionTitle env.theme (I18n.t env.language title)
    , if canEditValues model then
        fieldGrid
            (List.map
                (\field ->
                    UiInput.numericInput env.theme
                        { label = nutrientLabel env.language field
                        , value = field.text
                        , onChange = NutrientChanged field.code
                        }
                )
                model.nutrients
            )

      else
        Element.column [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
            (List.map
                (\field ->
                    Element.row [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
                        [ Element.paragraph [ Element.width Element.fill ]
                            [ Element.text (nutrientLabel env.language field) ]
                        , Element.el (Element.alignRight :: Typography.numeral Typography.sizeBody)
                            (Element.text field.text)
                        ]
                )
                model.nutrients
            )
    ]


nutrientLabel : Language -> NutrientField -> String
nutrientLabel language field =
    labelWithUnit (View.Nutrients.nutrientLabel language field.code) field.unit


{-| Some nutrient names already end in their unit.
-}
labelWithUnit : String -> String -> String
labelWithUnit label unit =
    if String.isEmpty unit || String.endsWith ("(" ++ unit ++ ")") label then
        label

    else
        label ++ " (" ++ unit ++ ")"


fieldGrid : List (Element msg) -> Element msg
fieldGrid fields =
    Element.wrappedRow [ Element.width Element.fill, Element.spacing DesignTokens.space12 ]
        (List.map
            (Element.el [ Element.width (Element.fill |> Element.minimum fieldMinimumWidth) ])
            fields
        )


{-| Two amount fields fit side by side on the smallest phone.
-}
fieldMinimumWidth : Int
fieldMinimumWidth =
    136


actionsView : Env -> Element Msg
actionsView env =
    Element.wrappedRow [ Element.width Element.fill, Element.spacing DesignTokens.space8 ]
        [ button env Button.Primary TidChatDone DoneClicked
        , button env Button.Ghost TidCommonCancel CancelClicked
        , button env Button.DestructiveGhost TidChatRemoveFromCard RemoveClicked
        ]


button : Env -> Button.ButtonTone -> TranslationId -> Msg -> Element Msg
button env tone label onPress =
    Button.textButton env.device
        env.theme
        { tone = tone
        , width = Button.ContentWidth
        , label = I18n.t env.language label
        , onPress = onPress
        , submitState = Nothing
        , submittingLabel = Nothing
        , trailing = Nothing
        }
